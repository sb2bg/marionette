# BUGGIFY

BUGGIFY is Marionette's hook for domain-specific fault points: dropping a
packet, delaying a response, returning a write error, forcing a retry.
Marionette decides whether a hook fires and records the decision. User code
decides what firing means.

The API lives on `Env`:

```zig
if (try env.buggify(.drop_packet, .percent(20))) {
    return error.PacketDropped;
}
```

## Behavior

- **Production:** construct `Env` with buggify disabled, so `env.buggify`
  always returns `false`.
- **Simulation:** envs returned by `world.simulate` draw through `env.io()`
  into the world's single PRNG according to the supplied `BuggifyRate`.
- **Trace:** each evaluation records
  `buggify hook=<name> rate=<n>/<d> roll=<value> fired=<bool>`.
- **Firing rule:** a roll drawn from `0..d` fires when it is at least `d - n`,
  so a zero roll never fires. Every simulator fault rate follows the same
  rule.
- **Invalid rates:** return `error.InvalidRate` before any random draw or
  trace event.

## Example

```zig
pub fn sendPacket(env: anytype, packet_id: u64) !void {
    const io = env.io();
    var source: std.Random.IoSource = .{ .io = io };
    const latency_ns = source.interface().intRangeLessThan(u64, 0, 1_000);
    try std.Io.sleep(io, .fromNanoseconds(latency_ns), .awake);

    if (try env.buggify(.drop_packet, .percent(20))) {
        return SendError.PacketDropped;
    }

    _ = packet_id;
}
```
