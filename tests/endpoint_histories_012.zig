//! Receiver polling must not alter packet fate or order. Each of the four
//! ticks selects one of eight control actions, then two hosts send to the
//! same receiver. Keep spare queue capacity so polling cannot affect sends.
const std = @import("std");
const mar = @import("marionette");
const History = struct {
    bytes: [8]u8 = @splat(0),
    count: usize = 0,

    fn drain(self: *History, receiver: anytype) !void {
        while (try receiver.poll()) |item| {
            try std.testing.expect(self.count < self.bytes.len);
            self.bytes[self.count] = item.message;
            self.count += 1;
        }
    }
};

fn run(code: usize, immediate: bool, raw_clock: bool) !History {
    // Reuse stack storage for these small, short-lived worlds.
    var bytes: [128 * 1024]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&bytes);
    var w = try mar.World.init(storage.allocator(), .{ .seed = 42 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 3, .path_capacity = 8 } });
    const control = sim.control.network;
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    const c = try sim.endpoint(u8, 2);
    var history: History = .{};
    try control.setLatency(.{ .min_latency_ns = 1 });
    var digits = code;
    for (0..4) |i| {
        switch (digits % 8) {
            0 => {},
            1 => _ = try control.cut(0, 2, .{ .mode = .drop, .duration_ns = 2 }),
            2 => _ = try control.cut(0, 2, .{ .mode = .hold, .duration_ns = 3 }),
            3 => try control.clog(1, 2, 2),
            4 => try control.setNode(2, false),
            5 => try control.setNode(2, true),
            6 => try control.setLink(0, 2, false),
            7 => try control.heal(),
            else => unreachable,
        }
        digits /= 8;
        try a.send(2, @intCast(i * 2 + 1));
        try b.send(2, @intCast(i * 2 + 2));
        if (raw_clock) try w.runFor(1) else try sim.control.runFor(1);
        if (immediate) try history.drain(c);
    }
    if (raw_clock) try w.runFor(5) else try sim.control.runFor(5);
    try control.heal();
    try history.drain(c);
    return history;
}

test "4096 four-operation histories give the same outcome with prompt, delayed and lazy resolution" {
    for (0..8 * 8 * 8 * 8) |code| {
        // Read the octal digits from right to left to recover the actions.
        errdefer {
            var buffer: [64]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "network history {o}\n", .{code}) catch unreachable;
            std.Io.File.stderr().writeStreamingAll(std.testing.io, message) catch {};
        }
        const expected = try run(code, true, false);
        try std.testing.expectEqualDeep(expected, try run(code, false, false));
        try std.testing.expectEqualDeep(expected, try run(code, false, true));
    }
}
