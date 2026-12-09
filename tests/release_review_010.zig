//! 0.10 release review: concurrent file writes that must not lose data,
//! replay exit codes, and cleanup kills kept out of fault coverage.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;

const seeds = 32;
const disk: mar.World.SimulateOptions = .{ .disk = .{ .sector_size = 4, .min_latency_ns = 5 } };

fn writeAt(io: Io, file: Io.File, bytes: []const u8, offset: u64) !void {
    try file.writePositionalAll(io, bytes, offset);
}

test "release review: disjoint positional writes in one sector keep both bytes" {
    for (1..seeds + 1) |seed| {
        var world = try mar.World.init(std.testing.allocator, .{ .seed = seed });
        defer world.deinit();
        const sim = try world.simulate(disk);
        const io = sim.env.io();
        const file = try Io.Dir.cwd().createFile(io, "f", .{ .read = true });
        defer file.close(io);
        try file.writePositionalAll(io, &.{ 0, 0, 0, 0 }, 0);
        var a = try Io.concurrent(io, writeAt, .{ io, file, "A", 0 });
        var b = try Io.concurrent(io, writeAt, .{ io, file, "B", 1 });
        try a.await(io);
        try b.await(io);
        var bytes: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 4), try file.readPositionalAll(io, &bytes, 0));
        try std.testing.expectEqualSlices(u8, &.{ 'A', 'B', 0, 0 }, &bytes);
    }
}

fn writeStreaming(io: Io, file: Io.File, bytes: []const u8) !void {
    try file.writeStreamingAll(io, bytes);
}

test "release review: concurrent streaming writes on one handle both land" {
    for (1..seeds + 1) |seed| {
        var world = try mar.World.init(std.testing.allocator, .{ .seed = seed });
        defer world.deinit();
        const sim = try world.simulate(disk);
        const io = sim.env.io();
        const file = try Io.Dir.cwd().createFile(io, "f", .{ .read = true });
        defer file.close(io);
        var a = try Io.concurrent(io, writeStreaming, .{ io, file, "AAAA" });
        var b = try Io.concurrent(io, writeStreaming, .{ io, file, "BBBB" });
        try a.await(io);
        try b.await(io);
        try std.testing.expectEqual(@as(u64, 8), try file.length(io));
        var bytes: [8]u8 = undefined;
        _ = try file.readPositionalAll(io, &bytes, 0);
        const ab = std.mem.eql(u8, &bytes, "AAAABBBB");
        const ba = std.mem.eql(u8, &bytes, "BBBBAAAA");
        try std.testing.expect(ab or ba);
    }
}

fn seekThenWrite(io: Io, file: Io.File) !void {
    // Lands while the other task's streaming write is parked on disk latency.
    try Io.sleep(io, .fromNanoseconds(1), .awake);
    try io.vtable.fileSeekTo(io.userdata, file, 0);
    try file.writeStreamingAll(io, "Z");
}

test "release review: a seek waits for a streaming write in progress" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(disk);
    const io = sim.env.io();
    const file = try Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    var a = try Io.concurrent(io, writeStreaming, .{ io, file, "AAAA" });
    var b = try Io.concurrent(io, seekThenWrite, .{ io, file });
    try a.await(io);
    try b.await(io);
    // The seek applies after the write's position update, as under a
    // kernel's file position lock, so "Z" overwrites the first byte.
    var bytes: [4]u8 = undefined;
    try std.testing.expectEqual(@as(u64, 4), try file.length(io));
    _ = try file.readPositionalAll(io, &bytes, 0);
    try std.testing.expectEqualSlices(u8, "ZAAA", &bytes);
}
