const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;

fn answer() u32 {
    return 42;
}

test "WASI simulation supports synchronous I/O and eager async" {
    var world = try mar.World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    const sim = try world.simulate(.{});
    const io = sim.env.io();
    const cwd = Io.Dir.cwd();
    const file = try cwd.createFile(io, "file", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "hello", 0);
    var bytes: [5]u8 = undefined;
    const n = try file.readPositionalAll(io, &bytes, 0);
    try std.testing.expectEqualStrings("hello", bytes[0..n]);

    var future = Io.async(io, answer, .{});
    try std.testing.expectEqual(@as(u32, 42), future.await(io));
    try std.testing.expectError(error.ConcurrencyUnavailable, Io.concurrent(io, answer, .{}));

    if (@sizeOf(Io.File.Permissions) == 0) {
        const before = world.traceBytes().len;
        try file.setPermissions(io, .default_file);
        try cwd.setPermissions(io, .default_dir);
        try cwd.setFilePermissions(io, "missing", .default_file, .{});
        try std.testing.expectEqual(before, world.traceBytes().len);
    }
}

test "WASI real disk reports unsupported mode changes with or without libc" {
    var disk = try mar.RealDisk.init(Io.Dir.cwd(), std.testing.io, .{});
    defer disk.deinit();
    try std.testing.expectError(error.OperationUnsupported, disk.disk().setMode(.{ .path = ".", .mode = 0o700 }));
}
