# A Graceful Shutdown That Only Worked Because of Thread Preemption

[dusty](https://github.com/lalinsky/dusty) is a small HTTP/1.1 client and
server library written against Zig's injectable `std.Io`. Marionette can
therefore run it unmodified on a simulated network, a virtual clock, and a
cooperative scheduler. Testing connection pooling in the pinned dusty 0.1.0
turned up two bugs. The first is an ordinary pool bug. The second is a
shutdown loop that has never terminated on its own: on a threaded runtime the
OS preempts it, and that is the only reason it ends.

Both reproduce under simulation on a single seed, and both are now fixed
upstream.

## Bug 1: the pool never evicts a dead connection

The scenario:

1. Make one keep-alive request, so a connection returns to the client's pool.
2. Kill the server process.
3. Fetch again, and retry on failure.

The first fetch after the kill fails with `WriteFailed`, which is correct: the
pooled connection is dead. Every retry then fails the same way. Marionette
records an `io.net.connect` event for each dial, and across three retries the
trace contains none. The client never opens a new connection. It takes the
same dead one out of the pool each time.

The cause is a missing flag. dusty's fetch path releases the connection back
to the pool on error, and the pool discards only connections marked `closing`.
Response-parsing failures set that flag. Write failures do not. A connection
that died between requests goes back into the pool, and because acquisition
scans most-recently-used first, it is always the one handed out.

Restarting the server does not help. I restarted it through Marionette's
process lifecycle hooks, confirmed it was reachable, and retried on the same
client: same failure. A fresh client with an empty pool succeeded on its first
attempt. In production, restarting an API server leaves every dusty client
that held a pooled connection unable to reach it until the client is
recreated.

This bug reproduces on every seed and needs no fault injection beyond the
process kill. Most of the afternoon went into writing the scenario and its
oracle, not into searching.

## Bug 2: the shutdown drain spins

The second scenario did not fail. It hung, with the test process at 99% CPU.

Marionette scenarios run on a virtual clock, so I added a harness task that
sleeps five virtual seconds and then dumps the tail of the trace. If something
were looping in simulated time, that task would fire almost immediately in
real time.

It never fired. A cooperative scheduler advances virtual time only when every
task is blocked, so a starved watchdog means some task is running without
reaching a suspension point. Virtual time was frozen, not looping. That also
explained why the deadlock detector was silent: it fires when all tasks are
blocked, and one task was permanently runnable.

Attaching `lldb` gave the location:

```text
frame #0: Io.Event.waitTimeout at Io.zig:1828
frame #1: server.Server.listen at server.zig:163
```

Line 163 is in dusty's graceful-shutdown drain:

```zig
while (true) {
    const remaining = self.active_connections.load(.acquire);
    if (remaining == 0) break;
    try self.last_connection_closed.waitTimeout(self.io, .{
        .duration = .{ .raw = std.Io.Duration.fromMilliseconds(100), .clock = .awake },
    });
}
```

The intent is clear: while connections remain, wait for one to close, then
re-check. The 100 ms timeout is also the documented shutdown contract, since
`waitTimeout` returns `error.Timeout` and the `try` propagates it out of
`listen` when a connection fails to drain.

The problem is that `last_connection_closed` is a `std.Io.Event`, and
`std.Io.Event` latches. Once set it stays set until reset, and nothing here
resets it. `waitTimeout` on a set event returns immediately, as documented. The
loop therefore has two behaviors:

- **No connection has ever closed.** The event is unset, the wait blocks, and
  the timeout propagates after 100 ms. This is the tested path.
- **Some connection has closed.** The event is set and the wait returns at
  once. If a handler is still active, `remaining` does not change, and the
  loop spins with no suspension point.

A server that has handled any traffic is always in the second state by the
time it shuts down.

## Why it went unnoticed

On a preemptive runtime the drain thread spins, but the OS still schedules the
connection handlers. They finish, `active_connections` reaches zero, and the
loop exits. The only symptom is one core at 100% for the duration of shutdown.

Under a cooperative scheduler nothing preempts the drain. It never yields, so
the handler that would decrement the counter never runs, so the counter never
reaches zero. The loop's termination was never a property of the code. It
depended on the thread scheduler.

Marionette's existing dusty shutdown scenario had been passing over the bug.
It shuts down while its only connection is still open, so no close has latched
the event and the drain blocks as intended. In a neighboring scenario,
deterministic wake ordering let the handlers exit before the canceled accept
loop resumed. Each scenario missed the bug by one scheduling decision.

## What the simulator could not see

The investigation also exposed a gap in Marionette. A loop with no suspension
point is invisible from inside a cooperative simulation:

- The deadlock detector does not fire, because the task is runnable.
- A watchdog task cannot report, because nothing yields to it.
- The trace shows nothing, because only the spinning code is running and it
  emits no events.

The only signals came from outside the process: `ps` and a debugger.

The pool scenarios now tear the server down with a process kill instead of a
graceful cancel, which is also the closer model of the crash they simulate.
Marionette has since gained a
[step budget and liveness watchdog](../run.md#step-budget), so a task that
runs too long between suspension points becomes a named harness failure
instead of a hang. Antithesis handles this class with a hypervisor that owns
time. A library simulator can only detect the symptom.

## Reproducing

Both findings are recorded with reproduction details in
[`FOUND_BUGS.md`](https://github.com/sb2bg/marionette/blob/main/FOUND_BUGS.md)
as DUSTY-001 and DUSTY-002. The scenarios are ordinary validation code, about
four hundred lines including byte-exact oracles, running the unmodified
library.
