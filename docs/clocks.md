# Host Clocks

Simulated time is one timeline: the scheduler, timers, faults, and the trace
all run on it. By default every host reads that timeline directly, so
`std.Io.Clock.real`, `.awake`, and `.boot` agree on every host. Code that
compares timestamps across hosts, trusts a lease, or measures a timeout then
never sees two hosts disagree about time.

`SimulateOptions.clocks` gives each host its own clocks over the shared
timeline, and the control surface injects clock faults during a run.

## The Three Clocks

On each host:

- `awake` starts at the true start time plus the host's offset and runs at
  `1 + drift_ppm / 1,000,000` of true time. It never jumps.
- `boot` is `awake` plus the time the host spent suspended.
- `real` is `boot` plus every wall-clock jump, forward or backward.

A relative timeout on `.real` measures elapsed time, as on Linux, so it
follows `boot` and a jump does not shorten or stretch it. An absolute
deadline on `.real` follows the jumps. Readings round toward negative
infinity, so a slow clock can read the same value across a few true
nanoseconds.

## Options

```zig
const sim = try world.simulate(.{
    .network = .{ .nodes = 3 },
    .clocks = .{
        // Host 0 is fixed; hosts 1 and 2 draw their settings.
        .hosts = &.{.{ .offset_ns = 0, .drift_ppm = 0 }},
        .max_offset_ns = 50 * std.time.ns_per_ms,
        .max_drift_ppm = 200,
        .max_timer_delay_ns = 2 * std.time.ns_per_ms,
    },
});
```

- `hosts` fixes the offset and drift of the first hosts, by index.
- Every other host draws its offset from `[-max_offset_ns, max_offset_ns]`
  and its drift from `[-max_drift_ppm, max_drift_ppm]`. The draws are
  decisions (`clock.offset`, `clock.drift`) on the tape, so a capsule replays
  them.
- `max_timer_delay_ns` makes every timer fire late: a sleep, or a futex,
  connect, or batch wait with a timeout, draws a delay from
  `[0, max_timer_delay_ns]` (`clock.timer_delay`) when it arms.

Drift is bounded by 500,000 ppm so every clock keeps moving forward. More
`hosts` than the simulation has, or a drift past the bound, returns
`InvalidClockOptions`. A host whose offset or drift is not zero records
`clock.host host=<n> offset_ns=<offset> drift_ppm=<drift>` when the
simulation starts.

A storage domain uses the real clock of its lowest-numbered host. This
applies to automatic modification times and explicit `.now` timestamps
regardless of which host writes. Readings outside the disk's unsigned
nanosecond range clamp to the nearest endpoint. Explicit `.new` values
outside that range still fail. Storage latency uses the shared timeline.

A projected timeout past the last tick stays armed without a finite
wake time. A later change to its clock can bring the target into range.
Changing drift preserves the fractional reading.

## Clock Faults

```zig
try control.jumpClock(1, -2 * std.time.ns_per_s); // real clock steps back
try control.suspendClock(2, 30 * std.time.ns_per_s); // as after a resume
try control.setClockDrift(1, 150); // from now on
const reading = try control.hostClock(1, .real);
```

- `jumpClock` moves one host's `real` clock. Its `awake` and `boot` clocks
  do not move.
- `suspendClock` moves `boot` and `real` forward by the duration and leaves
  `awake` alone, as a host sees after resuming from suspend. Other hosts do
  not stop meanwhile.
- `setClockDrift` changes the rate from now on; readings stay continuous.

Each records an event (`clock.jump`, `clock.suspend`, `clock.drift`) and
moves every armed timeout, parked or not: a sleep, futex wait, connect, or
batch wait fires when its host's clock reaches the reading it waits for. A
fault that carries the clock past that reading fires it then, after its
timer delay; a timeout that already fired stays fired when the clock later
steps back. A fault in a run without clock options starts the clocks then,
every host on true time, and moves timeouts armed before it too. To inject
faults at seeded times and sizes, draw them with `Control.chooseIntLessThan`
in the scenario, so they are on the tape.

## Replay

Default clocks add no events or choices. Replay still requires a compatible
build and disk and network versions. Clock options are part of
`SimulateOptions`, so a capsule carries them, and every draw is a decision,
so a capsule replays the same clocks.
