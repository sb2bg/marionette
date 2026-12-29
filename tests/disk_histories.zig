//! A snapshot oracle for short histories. The model copies names on a
//! directory sync and bytes on a file sync. It never walks an undo log.
const std = @import("std");
const mar = @import("marionette");
const t = std.testing;

const paths = [_][]const u8{ "a", "b" };
const Op = enum { write_a, write_b, delete_a, delete_b, a_to_b, b_to_a, sync_a, sync_b, sync_dir };
const all = [_]Op{ .write_a, .write_b, .delete_a, .delete_b, .a_to_b, .b_to_a, .sync_a, .sync_b, .sync_dir };

const Snapshot = struct {
    // Two initial files and at most three fresh creations.
    names: [2]?usize = .{ 0, 1 },
    bytes: [5]?u8 = .{ 'A', 'B', null, null, null },

    fn check(self: Snapshot, disk: mar.Disk) !void {
        for (paths, self.names) |path, name| {
            const id = name orelse {
                try t.expectError(error.FileNotFound, disk.stat(.{ .path = path }));
                continue;
            };
            const stat = try disk.stat(.{ .path = path });
            try t.expectEqual(@as(u64, @intFromBool(self.bytes[id] != null)), stat.size);
            if (self.bytes[id]) |byte| {
                var actual: [1]u8 = undefined;
                try disk.read(.{ .path = path, .offset = 0, .buffer = &actual });
                try t.expectEqual(byte, actual[0]);
            }
        }
    }
};

fn put(disk: mar.Disk, path: []const u8, byte: u8) !void {
    try disk.write(.{ .path = path, .offset = 0, .bytes = &.{byte} });
}

fn checkSnapshot(steps: []const Op, profile: mar.CrashProfile) !void {
    var memory: [128 * 1024]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&memory);
    var world = try mar.World.init(storage.allocator(), .{ .seed = 7 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 1 } });
    const disk = sim.env.disk;
    var live = Snapshot{};
    var durable = live;
    for (paths, 0..) |path, i| {
        try put(disk, path, live.bytes[i].?);
        try disk.sync(.{ .path = path });
    }
    try disk.syncDir(.{ .path = "." });

    for (steps, 0..) |step, i| {
        const slot: usize = switch (step) {
            .write_b, .delete_b, .b_to_a, .sync_b => 1,
            else => 0,
        };
        const path = paths[slot];
        switch (step) {
            .write_a, .write_b => {
                const id = live.names[slot] orelse i + 2;
                const byte: u8 = @intCast('0' + i);
                try put(disk, path, byte);
                live.names[slot] = id;
                live.bytes[id] = byte;
            },
            .delete_a, .delete_b => {
                const deletion = disk.delete(.{ .path = path });
                if (live.names[slot] == null) try t.expectError(error.FileNotFound, deletion) else try deletion;
                live.names[slot] = null;
            },
            .a_to_b, .b_to_a => {
                const move = disk.rename(.{ .old_path = path, .new_path = paths[1 - slot] });
                if (live.names[slot]) |id| {
                    try move;
                    live.names[1 - slot] = id;
                    live.names[slot] = null;
                } else try t.expectError(error.FileNotFound, move);
            },
            .sync_a, .sync_b => {
                // Both low-level Disk implementations treat a sync of a
                // missing name as a no-op.
                try disk.sync(.{ .path = path });
                if (live.names[slot]) |id| durable.bytes[id] = live.bytes[id];
            },
            .sync_dir => {
                try disk.syncDir(.{ .path = "." });
                durable.names = live.names;
            },
        }
        try live.check(disk);
    }
    try sim.control.disk.crashWith(profile);
    try sim.control.disk.restart();
    const expected = if (profile == .clean) live else durable;
    try expected.check(disk);
}

test "portable disk agrees with an independent namespace and data snapshot at every prefix" {
    var cases = try mar.testing.Histories(Op, 3).init(&all, .{});
    while (cases.next()) |case| {
        for ([_]mar.CrashProfile{ .clean, .lost_write }) |profile| {
            errdefer {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "disk history {d} {s} {any}\n", .{ case.index, @tagName(profile), case.steps }) catch unreachable;
                std.Io.File.stderr().writeStreamingAll(t.io, msg) catch {};
            }
            try checkSnapshot(case.steps, profile);
        }
    }
}

const locations = [_][]const u8{ "a", "d/b", "d/c" };
const dirs = [_][]const u8{ ".", "d" };
const Move = struct {
    to: usize,
    sync_root: bool,
    sync_d: bool,
};

const moves = blk: {
    var choices: [12]Move = undefined;
    for (&choices, 0..) |*choice, index| {
        choice.* = .{ .to = index / 4, .sync_root = index & 1 != 0, .sync_d = index & 2 != 0 };
    }
    break :blk choices;
};

fn parent(slot: usize) usize {
    return @intFromBool(slot != 0);
}

fn checkMoves(steps: []const Move) !void {
    var memory: [128 * 1024]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&memory);
    var world = try mar.World.init(storage.allocator(), .{ .seed = 13 });
    defer world.deinit();
    const sim = try world.simulate(.{ .disk = .{ .sector_size = 1 } });
    const disk = sim.env.disk;
    try disk.createDir(.{ .path = "d" });
    const initial = [3]?u8{ 'A', 'B', 'C' };
    for (locations, initial) |name, byte| {
        try put(disk, name, byte.?);
        try disk.sync(.{ .path = name });
    }
    for (dirs) |dir| try disk.syncDir(.{ .path = dir });

    // The only moving identity is A. Track each directory's last barrier.
    // A durable move requires all earlier moves of A, so recovery is the
    // snapshot after the latest move covered by both of its parents.
    var synced_at: [2]usize = .{ 0, 0 };
    var from: usize = 0;
    for (steps, 1..) |step, time| {
        try disk.rename(.{ .old_path = locations[from], .new_path = locations[step.to] });
        from = step.to;
        for (dirs, [_]bool{ step.sync_root, step.sync_d }, 0..) |dir, sync, i| {
            if (sync) {
                try disk.syncDir(.{ .path = dir });
                synced_at[i] = time;
            }
        }
    }
    var expected = initial;
    var live = initial;
    from = 0;
    for (steps, 1..) |step, time| {
        if (step.to == from) continue;
        live[from] = null;
        live[step.to] = 'A';
        if (@min(synced_at[parent(from)], synced_at[parent(step.to)]) >= time) expected = live;
        from = step.to;
    }
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    for (locations, expected) |name, value| {
        if (value) |byte| {
            var actual: [1]u8 = undefined;
            try disk.read(.{ .path = name, .offset = 0, .buffer = &actual });
            try t.expectEqual(byte, actual[0]);
        } else try t.expectError(error.FileNotFound, disk.stat(.{ .path = name }));
    }
}

test "cross-directory rename chains retain exactly the last fully synced destination" {
    var cases = try mar.testing.Histories(Move, 3).init(&moves, .{});
    while (cases.next()) |case| {
        errdefer {
            var buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "rename history {d}\n", .{case.index}) catch unreachable;
            std.Io.File.stderr().writeStreamingAll(t.io, msg) catch {};
        }
        try checkMoves(case.steps);
    }
}

const FileOp = enum { left, right, positional, shrink, grow, rename, unlink, replace };
const Contents = struct {
    bytes: [8]u8 = @splat(0),
    len: usize = 0,

    fn read(io: std.Io, file: std.Io.File) !Contents {
        var result: Contents = .{};
        result.len = try file.readPositionalAll(io, &result.bytes, 0);
        try t.expectEqual(try file.length(io), result.len);
        return result;
    }
};

// Probe the surviving offset after closing either description. A fresh
// lookup must see the same bytes until an unlink or replacement separates
// the name from the original inode.
fn checkOpenFiles(io: std.Io, dir: std.Io.Dir, steps: []const FileOp, close_left: bool) !Contents {
    var name: usize = 0;
    var linked = true;
    const left = try dir.createFile(io, paths[name], .{ .read = true });
    defer dir.deleteFile(io, paths[name]) catch unreachable;
    var left_open = true;
    defer if (left_open) left.close(io);
    const right = try dir.openFile(io, paths[name], .{ .mode = .read_write });
    var right_open = true;
    defer if (right_open) right.close(io);
    for (steps) |step| switch (step) {
        .left => try left.writeStreamingAll(io, "L"),
        .right => try right.writeStreamingAll(io, "R"),
        .positional => try left.writePositionalAll(io, "p", 2),
        .shrink => try right.setLength(io, 0),
        .grow => try left.setLength(io, 5),
        .rename => {
            try dir.rename(paths[name], dir, paths[1 - name], io);
            name = 1 - name;
        },
        .unlink, .replace => {
            if (step == .unlink) try dir.deleteFile(io, paths[name]);
            const fresh = if (step == .unlink) name else 1 - name;
            const replacement = try dir.createFile(io, paths[fresh], .{ .exclusive = true });
            defer replacement.close(io);
            try replacement.writeStreamingAll(io, "new");
            if (step == .replace) try dir.rename(paths[fresh], dir, paths[name], io);
            linked = false;
        },
    };
    if (close_left) {
        left.close(io);
        left_open = false;
    } else {
        right.close(io);
        right_open = false;
    }
    const survivor = if (close_left) right else left;
    try survivor.writeStreamingAll(io, "!");
    const result = try Contents.read(io, survivor);
    const reopened = try dir.openFile(io, paths[name], .{});
    defer reopened.close(io);
    const current = try Contents.read(io, reopened);
    if (linked) {
        try t.expectEqualDeep(result, current);
    } else {
        try t.expectEqual(0, (try survivor.stat(io)).nlink);
        try t.expectEqualStrings("new", current.bytes[0..current.len]);
    }
    return result;
}

test "open file offsets and bytes match native std.Io across renames, replacements and unlinks" {
    switch (@import("builtin").os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var cases = try mar.testing.Histories(FileOp, 3).init(std.enums.values(FileOp), .{});
    while (cases.next()) |case| {
        for ([_]bool{ false, true }) |close_left| {
            errdefer {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "file history {d} close_left={} {any}\n", .{ case.index, close_left, case.steps }) catch unreachable;
                std.Io.File.stderr().writeStreamingAll(t.io, msg) catch {};
            }
            const native = try checkOpenFiles(t.io, tmp.dir, case.steps, close_left);
            var memory: [256 * 1024]u8 = undefined;
            var storage = std.heap.FixedBufferAllocator.init(&memory);
            var world = try mar.World.init(storage.allocator(), .{ .seed = 13 });
            defer world.deinit();
            const sim = try world.simulate(.{ .disk = .{ .sector_size = 4 } });
            try t.expectEqualDeep(native, try checkOpenFiles(sim.env.io(), .cwd(), case.steps, close_left));
        }
    }
}
