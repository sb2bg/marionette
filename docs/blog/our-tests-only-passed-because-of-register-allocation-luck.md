# Our Tests Only Passed Because of Register Allocation Luck

Marionette runs every scenario twice and byte-compares the traces. That check
catches nondeterminism. It cannot catch a compiler generating wrong code for
the simulator itself, because both runs execute the same binary and a
miscompiled simulator replays its wrong behavior exactly.

This post is about one such bug. The ReleaseSafe test suite hung, I was wrong
about the cause twice, and the real cause fit in a six-line reproducer. The
bug is not in Marionette. One defect is in the inline assembly constraints of
Zig's standard-library fiber context switch. A second is the returns-twice
shape of that switch, which the optimizer is not told about. At the time of
writing, both are present on Zig master.

The investigation used Zig 0.16.0 on AArch64 macOS.

## The symptom

`zig build test -Doptimize=ReleaseSafe` did not finish. Two test binaries had
been at 100% CPU for forty minutes on a suite that takes seconds.

A `sample` of a stuck process showed it inside the deterministic scheduler's
`runUntilIdle`, in the first scheduler test: three tasks that yield a few
times and complete. Debug passed. ReleaseSafe hung every time.

## Not order dependence

The test passed in isolation and hung in the full suite, so I assumed an
earlier test was corrupting state. That was wrong. In Zig, `--test-filter`
changes what is compiled, not only what runs, so the isolated binary and the
full binary are different programs. The hang was binary-dependent: a given
compilation either always hung or never did.

Bisecting my working tree made that concrete:

| Tree                                             | Result              |
| ------------------------------------------------ | ------------------- |
| Committed HEAD                                   | passes              |
| HEAD plus a struct grown by eight bytes          | hangs               |
| HEAD plus `noinline` on the context switch wrapper | segfaults         |

The struct change had no behavioral meaning. HEAD was passing because of how
the code happened to be generated, and any perturbation changed the outcome.

## Two wrong theories

The hanging binary was in a state the source does not allow. The debugger's
typed view showed all three tasks completed and the ready queue empty, so the
loop should have exited. The disassembly showed the loop's exit condition
being loaded as a byte from a static constant in rodata. State that changes
across context switches had been folded into a compile-time value.

That suggested the optimizer was mismodeling the context switch, so I compared
`std.Io.fiber.contextSwitch` against the fiber implementation in
[zio](https://github.com/lalinsky/zio). Three differences stood out:

1. zio clobbers `nzcv`, the AArch64 condition flags. std does not, although
   its x86_64 variant clobbers `rflags`.
2. zio's asm has no output operands and hands the message off through memory.
   std returns the received message through a register output.
3. zio enters fibers through naked functions.

The first two gave testable hypotheses, and both were wrong:

- Adding the `nzcv` clobber changed nothing.
- Rebuilding the switch with no outputs and a memory handoff turned the hang
  into a segfault. The fault address decoded as two AArch64 `mov`
  instructions: code bytes dereferenced as a pointer.

The `nzcv` asymmetry is still a latent hazard and worth fixing upstream. It
was not this bug.

zio avoids the constraint failure described below because it has no register
output competing with its fixed inputs and clobbers. It still inlines a switch
that resumes through a local assembly label, so it is a useful reference but
not evidence that the returns-twice hazard is absent there.

## The dropped copy

The `noinline` variant was the useful one. With the switch out of line, the
function is thirty instructions and the crash is readable: the faulting
instruction is `ldp x0, x2, [x1]` with `x1 = 0`, while `x0` holds the valid
message pointer.

The wrapper receives its argument in `x0` per the calling convention. The asm
takes it in `x1` per its input constraint. There should be a `mov x1, x0`
between the prologue and the asm. The compiler never emitted one.

The constraints on `std.Io.fiber.contextSwitch` explain why:

```zig
: [received_message] "={x1}" (-> *const Switch),
: [message_to_send] "{x1}" (s),
: .{
    .x0 = true,
    .x1 = true,   // <- the bug
    .x2 = true,
    // ...
```

The message register is declared as the input, the output, and a clobber.
That is a conflicting constraint set. The compiler does not reject it. Under
register pressure it drops the copy of the input into the message register,
and the switch dereferences whatever the caller left in `x1`. Whether the
missing diagnostic or the bad lowering belongs to Zig's frontend or to LLVM is
for upstream to decide. The defective constraint set is in Zig's standard
library.

This accounts for every observation:

- **HEAD passed** because at each inlined call site the caller had already
  computed the message address into `x1`. The missing copy had no effect.
- **The eight-byte struct change hung** because it shifted register
  allocation. One site stopped using `x1`, the received message became a
  pointer to an unrelated rodata constant, and the scheduler read its loop
  state through it.
- **`noinline` crashed** because the argument now arrived in `x0`, so the
  missing copy was fatal immediately.
- **Debug passed** because unoptimized codegen materializes the constraints
  naively.
- **My zio-style rewrite failed** because I had copied the same clobber list
  into it.

## Reproducer

This fails with `error.InputCopyDropped` at `-OReleaseSafe`. The disassembly
shows `passThrough` returning the caller's stale `x1` without loading its
argument:

```zig
noinline fn passThrough(p: *const u64) *const u64 {
    return asm volatile (""
        : [out] "={x1}" (-> *const u64),
        : [in] "{x1}" (p),
        : .{ .x0 = true, .x1 = true, .x2 = true, .memory = true });
}

pub fn main() !void {
    var value: u64 = 42;
    if (passThrough(&value) != &value) return error.InputCopyDropped;
}
```

It involves no fibers, no scheduler, and no Marionette code.

## The second bug

Fixing the constraints cured the `noinline` crash but not the struct-resize
hang. An instruction-level step trace showed a residual cycle of twenty-one
instructions with one branch wired wrong. The path for "no timers pending,
return false, exit the loop" jumped back to the loop head, into a block that
tested a byte of a materialized constant laid out like an error union
`{ err = 0, payload = true }`. The optimizer had constant-folded one arm of
the scheduler's exit decision and merged the control flow around it.

The underlying issue is the shape of the std switch. The asm resumes at a
local label that other executions of the same code re-enter. That is
setjmp-like, returns-twice control flow, and nothing in the constraints tells
LLVM about it. Once the switch is inlined into a hot loop, the optimizer makes
assumptions the label violates.

The mitigation is to keep the resume label inside a dedicated `noinline`
function, so every switch is a plain call from the caller's point of view.
Marionette's scheduler already kept its own suspension points opaque for this
reason after an earlier ReleaseSafe incident. The same rule had to be applied
to the switch primitive.

## The fix

Marionette carries a local copy of the context switch,
`correctedContextSwitch` in `src/fiber.zig`, with two changes:

1. The message register is removed from the clobber list in std's asm for
   aarch64, x86_64, and riscv64, and the missing `nzcv` clobber is added on
   aarch64.
2. The function is `noinline`, so the returns-twice label cannot be inlined
   into caller control flow.

Neither change is sufficient alone. I tested each separately. With both, the
two deterministic reproducers pass, along with the full Debug, ReleaseSafe,
and ReleaseFast suites and every validation harness. The struct change that
started the investigation is now harmless, which unblocked fiber stack guard
pages.

## What changed in how we test

- **Passing tests do not rule out codegen-dependent behavior.** The committed
  tree was one register allocation decision away from hanging, with every
  test green.
- **Perturbation finds these bugs.** An eight-byte struct resize and a
  one-keyword inlining change were the two most effective detectors in this
  investigation. Cheap changes to layout and inlining expose code that works
  by accident.
- **CI needs timeouts.** A ReleaseSafe hang looks like a slow build until it
  is sampled. A job timeout turns it into a failure.

## Upstream

The reproducer is filed as
[ziglang/zig#35724](https://codeberg.org/ziglang/zig/issues/35724) on
Codeberg. Marionette's local copy carries a note to remove it once the fix
lands.

Comparing against zio narrowed the search even though its two most visible
differences were not the cause.
