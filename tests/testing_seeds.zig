//! `mar.testing.Seeds`: a seed loop for plain tests over `std.Io`.
const std = @import("std");
const mar = @import("marionette");

test "Seeds: each case is a fresh simulated network with per-host storage" {
    var cases = mar.testing.Seeds.init(.{
        .allocator = std.testing.allocator,
        .first_seed = 0,
        .count = 4,
        .world = .{ .tick_ns = std.time.ns_per_ms },
        .simulate = .{ .network = .{ .nodes = 3 } },
    });
    defer cases.deinit();

    var ran: usize = 0;
    while (try cases.next()) |sim| {
        const a = try sim.io(0);
        const b = try sim.io(1);
        // A file left by the previous case would make this exclusive create fail.
        var file = try std.Io.Dir.cwd().createFile(a, "state", .{ .exclusive = true });
        try file.writePositionalAll(a, "x", 0);
        file.close(a);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(b, "state", .{}));
        try sim.control().checkResources();
        ran += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), ran);
}
