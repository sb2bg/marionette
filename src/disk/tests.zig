const std = @import("std");

const clock_module = @import("../clock.zig");
const disk_model = @import("model.zig");
const DiskFaultOptions = @import("model.zig").DiskFaultOptions;
const SimDisk = @import("sim.zig").SimDisk;
const World = @import("../world.zig").World;

test "disk: writes and reads sector-aligned logical files" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{
        .path = "wal.log",
        .offset = 4,
        .bytes = "abcd",
    });

    var buffer: [8]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualStrings("\x00\x00\x00\x00abcd", &buffer);
    try std.testing.expectEqual(@as(clock_module.Timestamp, 20), world.now());
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.write op=0 path=wal.log offset=4 len=4 status=ok latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=1 path=wal.log offset=0 len=8 status=ok latency_ns=10") != null);
}

test "disk: trace names the portable v2 semantic contract" {
    try std.testing.expectEqual(
        disk_model.DiskSemanticContract.portable_v2,
        disk_model.disk_semantic_contract,
    );
    try std.testing.expectEqual(@as(u32, 8), disk_model.disk_semantic_version);

    var world = try World.init(std.testing.allocator, .{ .seed = 1234 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.model contract=portable_v2 version=8 sector_size=4 torn_write=sector_prefix reorder=crash_global_reverse lifecycle=identity_pending",
    ) != null);
}

test "disk: lifecycle operations are deterministic and trace-visible" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();
    const app_disk = disk.disk();

    try app_disk.write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try std.testing.expectEqual(@as(u64, 4), (try app_disk.stat(.{ .path = "wal.log" })).size);

    var small: [2]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 2), try app_disk.readSome(.{
        .path = "wal.log",
        .offset = 2,
        .buffer = &small,
    }));
    try std.testing.expectEqualStrings("cd", &small);

    var eof_buffer: [4]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 0), try app_disk.readSome(.{
        .path = "wal.log",
        .offset = 4,
        .buffer = &eof_buffer,
    }));
    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0xff)), &eof_buffer);

    try app_disk.setLength(.{ .path = "wal.log", .len = 2 });
    try std.testing.expectEqual(@as(u64, 2), (try app_disk.stat(.{ .path = "wal.log" })).size);

    try app_disk.rename(.{ .old_path = "wal.log", .new_path = "archive/wal.log" });
    try std.testing.expectError(error.FileNotFound, app_disk.stat(.{ .path = "wal.log" }));
    try std.testing.expectEqual(@as(u64, 2), (try app_disk.stat(.{ .path = "archive/wal.log" })).size);

    try app_disk.delete(.{ .path = "archive/wal.log" });
    try std.testing.expectError(error.FileNotFound, app_disk.stat(.{ .path = "archive/wal.log" }));

    const trace = world.traceBytes();
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.stat op=1 path=wal.log status=ok size=4 latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.read_some op=2 path=wal.log offset=2 requested_len=2 read_len=2 status=ok latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.set_length op=4 path=wal.log len=2 status=ok latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.rename op=6 path=wal.log new_path=archive/wal.log status=ok latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.delete op=9 path=archive/wal.log status=ok latency_ns=10") != null);
}

test "disk: sync consumes operation ids and escapes logical paths" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{});
    defer disk.deinit();

    try disk.disk().sync(.{ .path = "dir/wal 1.log" });

    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.sync op=0 path=dir/wal%201.log status=ok committed_writes=0 latency_ns=1") != null);
}

test "disk: rejects invalid paths, ranges, and latency options" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    try std.testing.expectError(
        error.InvalidAlignment,
        SimDisk.init(&world, .{ .sector_size = 0 }),
    );
    try std.testing.expectError(
        error.DurationNotTickAligned,
        SimDisk.init(&world, .{ .min_latency_ns = 11 }),
    );
    try std.testing.expectError(
        error.DurationNotTickAligned,
        SimDisk.init(&world, .{ .min_latency_ns = clock_module.default_tick_ns }),
    );

    var disk = try SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.InvalidPath, disk.disk().read(.{
        .path = "",
        .offset = 0,
        .buffer = &buffer,
    }));
    try std.testing.expectError(error.InvalidAlignment, disk.disk().read(.{
        .path = "wal.log",
        .offset = 1,
        .buffer = &buffer,
    }));
    try std.testing.expectError(error.InvalidAlignment, disk.disk().write(.{
        .path = "wal.log",
        .offset = 0,
        .bytes = "abc",
    }));
}

test "disk: write rejects an existing directory in every build mode" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "victim" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.control().setFaults(.{ .write_error_rate = .always() });
    try std.testing.expectError(error.IsDir, disk.disk().write(.{
        .path = "victim",
        .offset = 0,
        .bytes = "FILE",
    }));
    try disk.control().setFaults(.{});
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "victim" }));
    _ = try disk.disk().statDir(.{ .path = "victim" });
    var entries = try disk.disk().readDir(.{
        .allocator = std.testing.allocator,
        .path = ".",
    });
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 1), entries.entries.len);
    try std.testing.expectEqual(disk_model.DiskDirEntryKind.directory, entries.entries[0].kind);
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.write op=2 path=victim offset=0 len=4 status=is_dir latency_ns=1",
    ) != null);
}

test "disk: allocation failure while growing a directory listing releases every name" {
    var world = try World.init(std.testing.allocator, .{ .seed = 17 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{});
    defer disk.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var real = try @import("real.zig").RealDisk.init(tmp.dir, std.testing.io, .{});
    defer real.deinit();
    for ([_]disk_model.Disk{ disk.disk(), real.disk() }) |adapter| {
        try adapter.createDir(.{ .path = "dir" });
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
        try std.testing.expectError(error.OutOfMemory, adapter.readDir(.{
            .allocator = failing.allocator(),
            .path = ".",
        }));
    }
}

test "disk: rename onto a directory fails before committing source writes" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "victim" });
    try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "OLD!" });
    try disk.disk().sync(.{ .path = "source" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "NEW!" });

    try std.testing.expectError(error.IsDir, disk.disk().rename(.{
        .old_path = "source",
        .new_path = "victim",
    }));
    try disk.control().setFaults(.{ .crash_lost_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var source: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "source", .offset = 0, .buffer = &source });
    try std.testing.expectEqualStrings("OLD!", &source);
    _ = try disk.disk().statDir(.{ .path = "victim" });
    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "victim" }));
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.rename op=5 path=source new_path=victim status=is_dir latency_ns=1",
    ) != null);
}

test "disk: latency jitter is deterministic and traced" {
    var a = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer a.deinit();
    var b = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer b.deinit();

    var disk_a = try SimDisk.init(&a, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_a.deinit();
    var disk_b = try SimDisk.init(&b, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_b.deinit();

    try disk_a.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk_b.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });

    try std.testing.expectEqualStrings(a.traceBytes(), b.traceBytes());
    try std.testing.expect(std.mem.indexOf(u8, a.traceBytes(), "world.random_int_less_than site=disk.latency type=u64 less_than=3") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.traceBytes(), "disk.write op=0 path=wal.log offset=0 len=4 status=ok latency_ns=") != null);
}

test "disk: write errors do not mutate durable sectors" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.control().setFaults(.{ .write_error_rate = .always() });
    try std.testing.expectError(error.WriteError, disk.disk().write(.{
        .path = "wal.log",
        .offset = 0,
        .bytes = "zzzz",
    }));

    try disk.control().setFaults(.{});
    var buffer: [4]u8 = @splat(0xff);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=0 path=wal.log kind=write_error rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.write op=0 path=wal.log offset=0 len=4 status=io_error latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=1 path=wal.log offset=0 len=4 status=ok latency_ns=10") != null);
}

test "disk: read errors return before filling buffer" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.control().setFaults(.{ .read_error_rate = .always() });

    var buffer = [_]u8{ 'x', 'x', 'x', 'x' };
    try std.testing.expectError(error.ReadError, disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    }));

    try std.testing.expectEqualStrings("xxxx", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=1 path=wal.log kind=read_error rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=1 path=wal.log offset=0 len=4 status=io_error latency_ns=10") != null);
}

test "disk: corrupt read faults do not mutate durable sectors" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.control().setFaults(.{ .corrupt_read_rate = .always() });

    var corrupt_buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &corrupt_buffer,
    });
    try std.testing.expect(!std.mem.eql(u8, "abcd", &corrupt_buffer));

    try disk.control().setFaults(.{});
    var clean_buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &clean_buffer,
    });
    try std.testing.expectEqualStrings("abcd", &clean_buffer);

    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=1 path=wal.log kind=corrupt_read rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=1 path=wal.log offset=0 len=4 status=corrupt latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=2 path=wal.log offset=0 len=4 status=ok latency_ns=10") != null);
}

test "disk: scripted sector corruption persists across reads" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.control().corruptSector("wal.log", 0);

    var buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expect(!std.mem.eql(u8, "abcd", &buffer));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault path=wal.log offset=0 kind=scripted_corruption") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.read op=1 path=wal.log offset=0 len=4 status=corrupt latency_ns=10") != null);
}

test "disk: scripted sector corruption rejects a missing file" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try std.testing.expectError(
        error.FileNotFound,
        disk.control().corruptSector("missing.log", 0),
    );
    try std.testing.expectError(
        error.FileNotFound,
        disk.disk().stat(.{ .path = "missing.log" }),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "kind=scripted_corruption",
    ) == null);
}

test "disk: rejects invalid fault rates" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{});
    defer disk.deinit();
    const control = disk.control();

    try std.testing.expectError(error.InvalidRate, control.setFaults(.{
        .read_error_rate = .{ .numerator = 1, .denominator = 0 },
    }));
    try std.testing.expectError(error.InvalidRate, control.setFaults(.{
        .write_error_rate = .{ .numerator = 2, .denominator = 1 },
    }));
}

test "disk: fault traces are deterministic for the same seed" {
    var a = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer a.deinit();
    var b = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer b.deinit();

    var disk_a = try SimDisk.init(&a, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_a.deinit();
    var disk_b = try SimDisk.init(&b, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_b.deinit();

    const faults: DiskFaultOptions = .{
        .read_error_rate = .oneIn(2),
        .write_error_rate = .oneIn(2),
        .corrupt_read_rate = .oneIn(2),
    };
    try disk_a.control().setFaults(faults);
    try disk_b.control().setFaults(faults);

    disk_a.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" }) catch |err| switch (err) {
        error.WriteError => {},
        else => return err,
    };
    disk_b.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" }) catch |err| switch (err) {
        error.WriteError => {},
        else => return err,
    };

    var buffer_a: [4]u8 = @splat(0);
    disk_a.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &buffer_a }) catch |err| switch (err) {
        error.ReadError => {},
        else => return err,
    };

    var buffer_b: [4]u8 = @splat(0);
    disk_b.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &buffer_b }) catch |err| switch (err) {
        error.ReadError => {},
        else => return err,
    };

    try std.testing.expectEqualStrings(a.traceBytes(), b.traceBytes());
}

test "disk: sync makes pending writes survive crash" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try disk.control().setFaults(.{ .crash_lost_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualStrings("abcd", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.sync op=1 path=wal.log status=ok committed_writes=1 latency_ns=10") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash pending_writes=0 landed=0 lost=0 torn=0") != null);
}

test "disk: crash can lose file metadata without directory sync" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try std.testing.expectEqual(@as(u64, 4), (try disk.disk().stat(.{ .path = "wal.log" })).size);

    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "wal.log" }));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=0 path=. kind=crash_lost_metadata rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash_metadata op=0 dir=. kind=create result=lost") != null);
}

test "disk: directory sync makes file metadata survive crash" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectEqual(@as(u64, 4), (try disk.disk().stat(.{ .path = "wal.log" })).size);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.sync_dir op=2 path=. status=ok committed_metadata=1 latency_ns=10") != null);
}

test "disk: crash can roll back unsynced delete and rename metadata" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try disk.disk().syncDir(.{ .path = "." });

    try disk.disk().rename(.{ .old_path = "wal.log", .new_path = "archive/wal.log" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectEqual(@as(u64, 4), (try disk.disk().stat(.{ .path = "wal.log" })).size);
    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "archive/wal.log" }));

    try disk.control().setFaults(.{});
    try disk.disk().rename(.{ .old_path = "wal.log", .new_path = "archive/wal.log" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().syncDir(.{ .path = "archive" });
    try disk.disk().delete(.{ .path = "archive/wal.log" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectEqual(@as(u64, 4), (try disk.disk().stat(.{ .path = "archive/wal.log" })).size);
}

test "disk: later kept create wins over an earlier lost delete" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "victim", .offset = 0, .bytes = "OLD!" });
    try disk.disk().sync(.{ .path = "victim" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().delete(.{ .path = "victim" });
    try disk.disk().write(.{ .path = "victim", .offset = 0, .bytes = "NEW!" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    var entries = try disk.disk().readDir(.{
        .allocator = std.testing.allocator,
        .path = ".",
    });
    defer entries.deinit();
    var victim_count: usize = 0;
    for (entries.entries) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, "victim")) victim_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), victim_count);

    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "victim", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("NEW!", &recovered);
}

test "disk: later kept source create wins over an earlier lost rename" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "SRC!" });
    try disk.disk().sync(.{ .path = "source" });
    try disk.disk().write(.{ .path = "target", .offset = 0, .bytes = "DST!" });
    try disk.disk().sync(.{ .path = "target" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().rename(.{ .old_path = "source", .new_path = "target" });
    try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "NEW!" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    var entries = try disk.disk().readDir(.{
        .allocator = std.testing.allocator,
        .path = ".",
    });
    defer entries.deinit();
    var source_count: usize = 0;
    var target_count: usize = 0;
    for (entries.entries) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, "source")) source_count += 1;
        if (std.mem.eql(u8, entry.name, "target")) target_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), source_count);
    try std.testing.expectEqual(@as(usize, 1), target_count);

    var source: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "source", .offset = 0, .buffer = &source });
    try std.testing.expectEqualStrings("NEW!", &source);
    var target: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "target", .offset = 0, .buffer = &target });
    try std.testing.expectEqualStrings("DST!", &target);
}

test "disk: later kept rename wins over an older lost rename of the same file" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "a" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().rename(.{ .old_path = "a", .new_path = "b" });
    try disk.disk().rename(.{ .old_path = "b", .new_path = "c" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "a" }));
    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "b" }));
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "c", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.crash_metadata op=4 dir=. kind=rename result=kept",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.crash_metadata op=3 dir=. kind=rename result=lost",
    ) != null);
}

test "disk: kept rename preserves the identity of an older lost create" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "a" });
    try disk.disk().rename(.{ .old_path = "a", .new_path = "b" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "a" }));
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "b", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: kept rename preserves an older-created destination directory" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "a" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().createDir(.{ .path = "d" });
    try disk.disk().rename(.{ .old_path = "a", .new_path = "d/a" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "d" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "d/a", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.crash_metadata op=4 dir=. kind=rename result=kept",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        world.traceBytes(),
        "disk.crash_metadata op=3 dir=. kind=create_dir result=lost",
    ) != null);
}

test "disk: kept file create preserves its older-created parent directory" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "d" });
    try disk.disk().write(.{ .path = "d/a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "d/a" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "d" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "d/a", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: kept child directory preserves its older-created parent" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "parent" });
    try disk.disk().createDir(.{ .path = "parent/child" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "parent" });
    _ = try disk.disk().statDir(.{ .path = "parent/child" });
}

test "disk: durable file preserves its unsynced parent directory" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "d" });
    try disk.disk().write(.{ .path = "d/a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "d/a" });
    try disk.disk().syncDir(.{ .path = "d" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "d" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "d/a", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: durable child directory preserves its unsynced parent" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "parent" });
    try disk.disk().createDir(.{ .path = "parent/child" });
    try disk.disk().syncDir(.{ .path = "parent" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "parent" });
    _ = try disk.disk().statDir(.{ .path = "parent/child" });
}

test "disk: durable rename destination preserves its unsynced parent" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "source" });
    try disk.disk().createDir(.{ .path = "destination" });
    try disk.disk().write(.{ .path = "source/a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "source/a" });
    try disk.disk().syncDir(.{ .path = "source" });
    try disk.disk().rename(.{ .old_path = "source/a", .new_path = "destination/a" });
    try disk.disk().syncDir(.{ .path = "source" });
    try disk.disk().syncDir(.{ .path = "destination" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "destination" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "destination/a", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: restored durable child preserves its unsynced parent" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "d" });
    try disk.disk().write(.{ .path = "d/a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "d/a" });
    try disk.disk().syncDir(.{ .path = "d" });
    try disk.disk().delete(.{ .path = "d/a" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "d" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "d/a", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: durable deep subtree preserves every unsynced ancestor" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "parent" });
    try disk.disk().createDir(.{ .path = "parent/child" });
    try disk.disk().createDir(.{ .path = "parent/child/grandchild" });
    try disk.disk().write(.{ .path = "parent/child/grandchild/a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "parent/child/grandchild/a" });
    try disk.disk().syncDir(.{ .path = "parent/child/grandchild" });
    try disk.disk().syncDir(.{ .path = "parent/child" });
    try disk.disk().syncDir(.{ .path = "parent" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try disk.disk().statDir(.{ .path = "parent" });
    _ = try disk.disk().statDir(.{ .path = "parent/child" });
    _ = try disk.disk().statDir(.{ .path = "parent/child/grandchild" });
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{
        .path = "parent/child/grandchild/a",
        .offset = 0,
        .buffer = &recovered,
    });
    try std.testing.expectEqualStrings("DATA", &recovered);
}

test "disk: all-lost flat directory recovery handles a large batch" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    for (0..1024) |index| {
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "directory-{d}", .{index});
        try disk.disk().createDir(.{ .path = path });
    }
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var entries = try disk.disk().readDir(.{
        .allocator = std.testing.allocator,
        .path = ".",
    });
    defer entries.deinit();
    try std.testing.expectEqual(@as(usize, 0), entries.entries.len);
}

test "disk: later kept directory wins over an earlier lost file delete" {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "victim", .offset = 0, .bytes = "FILE" });
    try disk.disk().sync(.{ .path = "victim" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().delete(.{ .path = "victim" });
    try disk.disk().createDir(.{ .path = "victim" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, disk.disk().stat(.{ .path = "victim" }));
    _ = try disk.disk().statDir(.{ .path = "victim" });
    var entries = try disk.disk().readDir(.{
        .allocator = std.testing.allocator,
        .path = ".",
    });
    defer entries.deinit();
    var victim_count: usize = 0;
    for (entries.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "victim")) victim_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), victim_count);
    try std.testing.expectEqual(disk_model.DiskDirEntryKind.directory, entries.entries[0].kind);
}

test "disk: mixed rename replacement outcomes preserve unique paths" {
    for (0..16) |seed| {
        var world = try World.init(std.testing.allocator, .{ .seed = seed, .tick_ns = 1 });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
        defer disk.deinit();

        try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "SRC!" });
        try disk.disk().sync(.{ .path = "source" });
        try disk.disk().write(.{ .path = "target", .offset = 0, .bytes = "OLD!" });
        try disk.disk().sync(.{ .path = "target" });
        try disk.disk().syncDir(.{ .path = "." });
        try disk.disk().rename(.{ .old_path = "source", .new_path = "target" });
        try disk.disk().delete(.{ .path = "target" });
        try disk.disk().write(.{ .path = "target", .offset = 0, .bytes = "NEW!" });
        try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
        try disk.control().crash();
        try disk.control().restart();

        var entries = try disk.disk().readDir(.{
            .allocator = std.testing.allocator,
            .path = ".",
        });
        defer entries.deinit();
        var source_count: usize = 0;
        var target_count: usize = 0;
        for (entries.entries) |entry| {
            if (std.mem.eql(u8, entry.name, "source")) source_count += 1;
            if (std.mem.eql(u8, entry.name, "target")) target_count += 1;
        }
        try std.testing.expect(source_count <= 1);
        try std.testing.expect(target_count <= 1);
    }
}

test "disk: crash can lose unflushed pending writes" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk.control().setFaults(.{ .crash_lost_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var buffer: [4]u8 = @splat(0xff);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=0 path=wal.log kind=crash_lost_write rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash_write op=0 path=wal.log offset=0 len=4 result=lost") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash pending_writes=1 landed=0 lost=1 torn=0") != null);
}

test "disk: torn writes land a prefix of whole sectors" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "WWWWYYYYZZZZ" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcdefghijkl" });
    try disk.control().setFaults(.{ .crash_torn_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var buffer: [12]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualStrings("abcdYYYYZZZZ", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=2 path=wal.log kind=crash_torn_write rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash_write op=2 path=wal.log offset=0 len=12 result=torn") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash pending_writes=1 landed=0 lost=0 torn=1") != null);
}

test "disk: a torn one-sector write does not damage durable truth" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "safe" });
    try disk.disk().sync(.{ .path = "wal.log" });
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "oops" });
    try disk.control().setFaults(.{ .crash_torn_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualStrings("safe", &buffer);
}

test "disk: crash-global reorder reverses pending writes" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "1111" });
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "2222" });
    try disk.control().setFaults(.{ .crash_reordered_write_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    var buffer: [4]u8 = @splat(0);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    });

    try std.testing.expectEqualStrings("1111", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.fault op=0 path=wal.log kind=crash_reordered_write rate=1/1 roll=0 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash_write op=1 path=wal.log offset=0 len=4 result=reordered") != null);
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.crash pending_writes=2 landed=0 lost=0 torn=0 reordered=2") != null);
}

test "disk: crash-global reorder classifies every reversed write" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "1111" });
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "2222" });
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "3333" });
    try disk.control().setFaults(.{ .crash_reordered_write_rate = .oneIn(2) });
    try disk.control().crash();
    try disk.control().restart();

    const trace = world.traceBytes();
    // At one in two the top roll fires; one fired roll reverses every write.
    try std.testing.expect(std.mem.indexOf(u8, trace, "roll=1 fired=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "roll=0 fired=false") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "result=landed") == null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, trace, "result=reordered"));
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.crash pending_writes=3 landed=0 lost=0 torn=0 reordered=3") != null);
}

test "disk: crashed disk rejects operations until restart" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1234, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{
        .sector_size = 4,
        .min_latency_ns = 10,
    });
    defer disk.deinit();

    try disk.control().crash();

    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.DiskCrashed, disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    }));
    try std.testing.expectError(error.DiskCrashed, disk.disk().write(.{
        .path = "wal.log",
        .offset = 0,
        .bytes = "abcd",
    }));
    try std.testing.expectError(error.DiskCrashed, disk.disk().sync(.{ .path = "wal.log" }));

    try disk.control().restart();
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
}

test "disk: crash traces are deterministic for the same seed" {
    var a = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer a.deinit();
    var b = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer b.deinit();

    var disk_a = try SimDisk.init(&a, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_a.deinit();
    var disk_b = try SimDisk.init(&b, .{
        .sector_size = 4,
        .min_latency_ns = 10,
        .latency_jitter_ns = 20,
    });
    defer disk_b.deinit();

    const faults: DiskFaultOptions = .{
        .crash_lost_write_rate = .oneIn(2),
        .crash_torn_write_rate = .oneIn(2),
    };
    try disk_a.control().setFaults(faults);
    try disk_b.control().setFaults(faults);

    try disk_a.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk_b.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    try disk_a.control().crash();
    try disk_b.control().crash();

    try std.testing.expectEqualStrings(a.traceBytes(), b.traceBytes());
}

test "disk: crash allocation failure leaves pending and durable state retryable" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xA110C, .tick_ns = 10 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "abcd" });
    const trace_before = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(trace_before);
    const event_before = world.nextEventIndex();

    // The landing-list allocation succeeds; staging the first new durable
    // file then fails. The live disk must still contain the pending write.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    world.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, disk.control().crash());
    world.allocator = std.testing.allocator;

    try std.testing.expectEqualStrings(trace_before, world.traceBytes());
    try std.testing.expectEqual(event_before, world.nextEventIndex());
    var visible: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &visible });
    try std.testing.expectEqualStrings("abcd", &visible);

    try disk.control().crash();
    try disk.control().restart();
    var recovered: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &recovered });
    try std.testing.expectEqualStrings("abcd", &recovered);
}

fn crashMetadataAllocationFailureSweep(allocator: std.mem.Allocator) !void {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xA11CE, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 2 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "deleted", .offset = 0, .bytes = "DELETE" });
    try disk.disk().sync(.{ .path = "deleted" });
    try disk.disk().write(.{ .path = "source", .offset = 0, .bytes = "SOURCE" });
    try disk.disk().sync(.{ .path = "source" });
    try disk.disk().write(.{ .path = "target", .offset = 0, .bytes = "TARGET" });
    try disk.disk().sync(.{ .path = "target" });
    try disk.disk().syncDir(.{ .path = "." });

    try disk.disk().createDir(.{ .path = "volatile" });
    try disk.disk().delete(.{ .path = "deleted" });
    try disk.disk().rename(.{ .old_path = "source", .new_path = "target" });
    try disk.disk().write(.{ .path = "volatile/new", .offset = 0, .bytes = "PENDING!" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    world.allocator = allocator;
    const crash_result = disk.control().crash();
    world.allocator = std.testing.allocator;
    crash_result catch |err| {
        // Every failed staging point must leave the original pending state
        // coherent enough for the same crash to succeed on retry.
        try disk.control().crash();
        return err;
    };
}

test "disk: crash staging is leak-free across metadata allocation failures" {
    var reached_success = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        crashMetadataAllocationFailureSweep(failing.allocator()) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        reached_success = true;
        break;
    }
    try std.testing.expect(reached_success);
}

fn keptEntryDependencyAllocationFailureSweep(allocator: std.mem.Allocator) !void {
    var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    try disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "DATA" });
    try disk.disk().sync(.{ .path = "a" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().createDir(.{ .path = "d" });
    try disk.disk().rename(.{ .old_path = "a", .new_path = "d/a" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });

    const trace_before = try std.testing.allocator.dupe(u8, world.traceBytes());
    defer std.testing.allocator.free(trace_before);
    const event_before = world.nextEventIndex();
    world.allocator = allocator;
    const crash_result = disk.control().crash();
    world.allocator = std.testing.allocator;
    crash_result catch |err| {
        try std.testing.expectEqualStrings(trace_before, world.traceBytes());
        try std.testing.expectEqual(event_before, world.nextEventIndex());
        try disk.control().crash();
        try disk.control().restart();
        _ = try disk.disk().statDir(.{ .path = "d" });
        _ = try disk.disk().stat(.{ .path = "d/a" });
        return err;
    };
    try disk.control().restart();
    _ = try disk.disk().statDir(.{ .path = "d" });
    _ = try disk.disk().stat(.{ .path = "d/a" });
}

test "disk: kept-entry directory dependencies retry across allocation failures" {
    var reached_success = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        keptEntryDependencyAllocationFailureSweep(failing.allocator()) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        reached_success = true;
        break;
    }
    try std.testing.expect(reached_success);
}

test "disk: crash staging does not clone unrelated durable media" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0xC0F, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    const durable = &@as([256]u8, @splat('D'));
    try disk.disk().write(.{ .path = "large.durable", .offset = 0, .bytes = durable });
    try disk.disk().sync(.{ .path = "large.durable" });
    try disk.disk().syncDir(.{ .path = "." });

    // A fully synced crash has no media to stage. Even the first allocator
    // failure must remain unobserved when the existing trace has capacity.
    var fail_first = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    world.allocator = fail_first.allocator();
    const clean_crash = disk.control().crash();
    world.allocator = std.testing.allocator;
    try clean_crash;
    try disk.control().restart();

    try disk.disk().write(.{ .path = "small.pending", .offset = 0, .bytes = "data" });

    // The old whole-media clone exhausted this budget while duplicating the
    // unrelated 64-sector file. Affected-media staging stays below it.
    var fail_clone = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 20 });
    world.allocator = fail_clone.allocator();
    const targeted_crash = disk.control().crash();
    world.allocator = std.testing.allocator;
    try targeted_crash;
    try disk.control().restart();

    var durable_after: [durable.len]u8 = undefined;
    try disk.disk().read(.{ .path = "large.durable", .offset = 0, .buffer = &durable_after });
    try std.testing.expectEqualStrings(durable, &durable_after);
    var small_after: [4]u8 = undefined;
    try disk.disk().read(.{ .path = "small.pending", .offset = 0, .buffer = &small_after });
    try std.testing.expectEqualStrings("data", &small_after);
}

test "disk: setLength staging does not clone unrelated durable media" {
    var world = try World.init(std.testing.allocator, .{ .seed = 0x5E7, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();

    const durable = &@as([256]u8, @splat('D'));
    try disk.disk().write(.{ .path = "large.durable", .offset = 0, .bytes = durable });
    try disk.disk().sync(.{ .path = "large.durable" });
    try disk.disk().syncDir(.{ .path = "." });
    try disk.disk().write(.{ .path = "small.pending", .offset = 0, .bytes = "data" });

    // Whole-media staging exhausted this budget while cloning the unrelated
    // 64-sector file. Target-file staging needs only a handful of allocations.
    var fail_clone = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 16 });
    world.allocator = fail_clone.allocator();
    const resize = disk.disk().setLength(.{ .path = "small.pending", .len = 8 });
    world.allocator = std.testing.allocator;
    try resize;

    var durable_after: [durable.len]u8 = undefined;
    try disk.disk().read(.{ .path = "large.durable", .offset = 0, .buffer = &durable_after });
    try std.testing.expectEqualStrings(durable, &durable_after);
    try std.testing.expectEqual(@as(u64, 8), (try disk.disk().stat(.{ .path = "small.pending" })).size);
    var small_after: [8]u8 = undefined;
    try disk.disk().read(.{ .path = "small.pending", .offset = 0, .buffer = &small_after });
    try std.testing.expectEqualStrings("data" ++ @as([4]u8, @splat(0)), &small_after);
}

test "disk: exhaustive tiny crash boundaries preserve unrelated durable truth" {
    for (0..4) |crash_after| {
        var world = try World.init(std.testing.allocator, .{
            .seed = 0xD15C + crash_after,
            .tick_ns = 1,
        });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{ .sector_size = 2 });
        defer disk.deinit();

        try disk.disk().write(.{ .path = "durable", .offset = 0, .bytes = "SAFE" });
        try disk.disk().sync(.{ .path = "durable" });
        try disk.disk().syncDir(.{ .path = "." });
        try disk.control().setFaults(.{
            .crash_lost_write_rate = .oneIn(2),
            .crash_torn_write_rate = .oneIn(2),
            .crash_reordered_write_rate = .oneIn(2),
            .crash_lost_metadata_rate = .oneIn(2),
        });
        try disk.control().crashAfterOps(crash_after);

        var crashed = false;
        for (0..4) |index| {
            const offset: u64 = @intCast(index * 2);
            disk.disk().write(.{
                .path = "pending",
                .offset = offset,
                .bytes = "xx",
            }) catch |err| switch (err) {
                error.DiskCrashed => {
                    crashed = true;
                    break;
                },
                else => return err,
            };
        }
        try std.testing.expect(crashed);
        try disk.control().restart();

        var durable: [4]u8 = undefined;
        try disk.disk().read(.{ .path = "durable", .offset = 0, .buffer = &durable });
        try std.testing.expectEqualStrings("SAFE", &durable);
    }
}

test "disk: every ordinary crash profile preserves unrelated durable truth" {
    for (0..16) |mask| {
        var world = try World.init(std.testing.allocator, .{
            .seed = 0xC0DE + mask,
            .tick_ns = 1,
        });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{ .sector_size = 2 });
        defer disk.deinit();

        try disk.disk().write(.{ .path = "truth", .offset = 0, .bytes = "SAFE" });
        try disk.disk().sync(.{ .path = "truth" });
        try disk.disk().syncDir(.{ .path = "." });
        try disk.disk().write(.{ .path = "pending", .offset = 0, .bytes = "11112222" });
        try disk.disk().write(.{ .path = "pending", .offset = 0, .bytes = "33334444" });
        try disk.control().setFaults(.{
            .crash_lost_write_rate = if (mask & 1 != 0) .always() else .never(),
            .crash_torn_write_rate = if (mask & 2 != 0) .always() else .never(),
            .crash_reordered_write_rate = if (mask & 4 != 0) .always() else .never(),
            .crash_lost_metadata_rate = if (mask & 8 != 0) .always() else .never(),
        });
        try disk.control().crash();
        try disk.control().restart();

        var durable: [4]u8 = undefined;
        try disk.disk().read(.{ .path = "truth", .offset = 0, .buffer = &durable });
        try std.testing.expectEqualStrings("SAFE", &durable);
    }
}

test "disk: sync metamorphically promotes a lost pending write to durable truth" {
    var unsynced_world = try World.init(std.testing.allocator, .{ .seed = 7 });
    defer unsynced_world.deinit();
    var unsynced = try SimDisk.init(&unsynced_world, .{ .sector_size = 4 });
    defer unsynced.deinit();
    try unsynced.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "data" });
    try unsynced.control().setFaults(.{ .crash_lost_write_rate = .always() });
    try unsynced.control().crash();
    try unsynced.control().restart();
    var absent: [4]u8 = undefined;
    try unsynced.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &absent });
    try std.testing.expectEqualStrings(&@as([4]u8, @splat(0)), &absent);

    var synced_world = try World.init(std.testing.allocator, .{ .seed = 7 });
    defer synced_world.deinit();
    var synced = try SimDisk.init(&synced_world, .{ .sector_size = 4 });
    defer synced.deinit();
    try synced.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "data" });
    try synced.disk().sync(.{ .path = "wal.log" });
    try synced.control().setFaults(.{ .crash_lost_write_rate = .always() });
    try synced.control().crash();
    try synced.control().restart();
    var present: [4]u8 = undefined;
    try synced.disk().read(.{ .path = "wal.log", .offset = 0, .buffer = &present });
    try std.testing.expectEqualStrings("data", &present);
}

test "disk: armed crash fires at the operation boundary and disarms" {
    var world = try World.init(std.testing.allocator, .{ .seed = 99, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    const control = disk.control();
    try control.setFaults(.{ .crash_lost_write_rate = .always() });

    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "aaaa" });
    try control.crashAfterOps(1);

    // One operation of budget: this write still runs and stays pending.
    try disk.disk().write(.{ .path = "wal.log", .offset = 4, .bytes = "bbbb" });

    // Budget exhausted: the next operation crashes the disk before doing
    // any work and fails like any post-crash operation.
    var buffer: [4]u8 = @splat(0xff);
    try std.testing.expectError(error.DiskCrashed, disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &buffer,
    }));

    try control.restart();

    // Both writes were pending at the crash and the always-lost fault ate
    // them; the disk runs normally again and the trigger stayed disarmed.
    var recovered: [8]u8 = @splat(0xff);
    try disk.disk().read(.{
        .path = "wal.log",
        .offset = 0,
        .buffer = &recovered,
    });
    try std.testing.expectEqualStrings(&@as([8]u8, @splat(0)), &recovered);

    const trace = world.traceBytes();
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.fault kind=armed_crash after_ops=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "disk.crash") != null);
}

test "disk: manual crash disarms a pending armed crash" {
    var world = try World.init(std.testing.allocator, .{ .seed = 100, .tick_ns = 10 });
    defer world.deinit();

    var disk = try SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 10 });
    defer disk.deinit();

    const control = disk.control();
    try control.crashAfterOps(0);
    try control.crash();
    try control.restart();

    // The manual crash consumed the armed trigger: operations run again.
    try disk.disk().write(.{ .path = "wal.log", .offset = 0, .bytes = "aaaa" });
}

test "disk: tracked crash outcomes survive rearming and failed crash landings" {
    const DiskControl = @import("control.zig").DiskControl;
    const FailingObserver = struct {
        fn prepare(_: *anyopaque) disk_model.DiskError!void {
            return error.OutOfMemory;
        }
        fn commit(_: *anyopaque) void {
            unreachable;
        }
    };
    var world = try World.init(std.testing.allocator, .{ .seed = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const control = disk.control();
    var trigger: DiskControl.CrashTrigger = .{};
    try control.crashAfterOpsTracked(0, &trigger);
    disk.setCrashObserver(.{ .ptr = &world, .prepare = FailingObserver.prepare, .commit = FailingObserver.commit });
    try std.testing.expectError(error.OutOfMemory, disk.disk().write(.{ .path = "data", .offset = 0, .bytes = "DATA" }));
    try std.testing.expect(!trigger.fired);
    disk.crash_observer = null;
    try std.testing.expectError(error.DiskCrashed, disk.disk().write(.{ .path = "data", .offset = 0, .bytes = "DATA" }));
    try std.testing.expect(trigger.fired);
    try control.restart();
    try control.crashAfterOps(1000);
    try std.testing.expect(!try control.disarmTrackedCrash(&trigger));
    try std.testing.expect(try control.disarmCrash());
    try std.testing.expect(trigger.fired);

    try control.crashAfterOpsTracked(0, &trigger);
    try std.testing.expect(!trigger.fired);
    try control.crash();
    try std.testing.expect(!trigger.fired);
}

test "disk: an empty directory can be removed and a non-empty one cannot" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const app = disk.disk();

    try app.createDir(.{ .path = "full" });
    try app.write(.{ .path = "full/file", .offset = 0, .bytes = "DATA" });
    try std.testing.expectError(error.DirNotEmpty, app.deleteDir(.{ .path = "full" }));
    try std.testing.expectError(error.FileNotFound, app.deleteDir(.{ .path = "missing" }));
    try std.testing.expectError(error.NotDir, app.deleteDir(.{ .path = "full/file" }));

    try app.delete(.{ .path = "full/file" });
    try app.deleteDir(.{ .path = "full" });
    try std.testing.expectError(error.FileNotFound, app.statDir(.{ .path = "full" }));
}

fn deleteDirAllocationFailureCase(fail_index: usize) !void {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    // Zero latency keeps the clock from recording, so the final status record
    // is the operation's only trace write.
    var disk = try SimDisk.init(&world, .{ .sector_size = 4, .min_latency_ns = 0 });
    defer disk.deinit();

    try disk.disk().createDir(.{ .path = "parent" });
    try disk.disk().createDir(.{ .path = "parent/child" });
    // A full trace forces that record to allocate.
    try world.trace_log.appendNTimes(world.allocator, 0, world.trace_log.capacity - world.trace_log.items.len);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = fail_index,
        .resize_fail_index = 0,
    });
    world.allocator = failing.allocator();
    defer world.allocator = std.testing.allocator;
    try disk.disk().deleteDir(.{ .path = "parent/child" });
}

test "disk: deleteDir allocation failures neither leak nor double-free the parent" {
    var reached_success = false;
    for (0..32) |fail_index| {
        deleteDirAllocationFailureCase(fail_index) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        reached_success = true;
        break;
    }
    try std.testing.expect(reached_success);
}

test "disk: an unsynced directory removal is lost in a crash, a synced one is kept" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const app = disk.disk();

    try app.createDir(.{ .path = "kept" });
    try app.createDir(.{ .path = "lost" });
    try app.syncDir(.{ .path = "." });
    try app.deleteDir(.{ .path = "kept" });
    try app.syncDir(.{ .path = "." });
    try app.deleteDir(.{ .path = "lost" });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, app.statDir(.{ .path = "kept" }));
    _ = try app.statDir(.{ .path = "lost" });
}

test "disk: a kept directory removal keeps the deletes it depended on" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const app = disk.disk();

    try app.createDir(.{ .path = "dir" });
    try app.write(.{ .path = "dir/file", .offset = 0, .bytes = "DATA" });
    try app.sync(.{ .path = "dir/file" });
    try app.syncDir(.{ .path = "dir" });
    try app.syncDir(.{ .path = "." });
    // The file delete is never synced; the removal of its directory is.
    try app.delete(.{ .path = "dir/file" });
    try app.deleteDir(.{ .path = "dir" });
    try app.syncDir(.{ .path = "." });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    try std.testing.expectError(error.FileNotFound, app.statDir(.{ .path = "dir" }));
    try std.testing.expectError(error.FileNotFound, app.stat(.{ .path = "dir/file" }));
}

test "disk: a kept directory removal does not make a recreated directory's entries durable" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const app = disk.disk();

    try app.createDir(.{ .path = "dir" });
    try app.syncDir(.{ .path = "." });
    try app.deleteDir(.{ .path = "dir" });
    try app.createDir(.{ .path = "dir" });
    try app.write(.{ .path = "dir/file", .offset = 0, .bytes = "DATA" });
    try app.sync(.{ .path = "dir/file" });
    // Only the parent is synced; the new entry inside "dir" never is.
    try app.syncDir(.{ .path = "." });
    try disk.control().setFaults(.{ .crash_lost_metadata_rate = .always() });
    try disk.control().crash();
    try disk.control().restart();

    _ = try app.statDir(.{ .path = "dir" });
    try std.testing.expectError(error.FileNotFound, app.stat(.{ .path = "dir/file" }));
}

test "disk: a pending directory removal that a crash keeps keeps what emptied it" {
    // Seed 2390 keeps the newest metadata and loses the next one at 1/2.
    for ([_]bool{ false, true }) |rename_out| {
        var world = try World.init(std.testing.allocator, .{ .seed = 2390, .tick_ns = 1 });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
        defer disk.deinit();
        const app = disk.disk();

        try app.createDir(.{ .path = "dir" });
        try app.write(.{ .path = "dir/file", .offset = 0, .bytes = "DATA" });
        try app.sync(.{ .path = "dir/file" });
        try app.syncDir(.{ .path = "dir" });
        try app.syncDir(.{ .path = "." });
        if (rename_out) {
            try app.rename(.{ .old_path = "dir/file", .new_path = "file" });
        } else {
            try app.delete(.{ .path = "dir/file" });
        }
        try app.deleteDir(.{ .path = "dir" });
        try disk.control().setFaults(.{ .crash_lost_metadata_rate = .oneIn(2) });
        try disk.control().crash();
        try disk.control().restart();

        try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "kind=delete_dir result=kept") != null);
        try std.testing.expectError(error.FileNotFound, app.statDir(.{ .path = "dir" }));
        try std.testing.expectError(error.FileNotFound, app.stat(.{ .path = "dir/file" }));
        if (rename_out) _ = try app.stat(.{ .path = "file" });
    }
}

test "disk: a capacity limit fails growing writes with NoSpaceLeft" {
    var world = try World.init(std.testing.allocator, .{ .seed = 1, .tick_ns = 1 });
    defer world.deinit();
    var disk = try SimDisk.init(&world, .{ .sector_size = 4 });
    defer disk.deinit();
    const app = disk.disk();

    try disk.control().setFaults(.{ .capacity_bytes = 8 });
    try app.write(.{ .path = "a", .offset = 0, .bytes = "AAAA" });
    try app.write(.{ .path = "b", .offset = 0, .bytes = "BBBB" });
    try std.testing.expectError(error.NoSpaceLeft, app.write(.{ .path = "b", .offset = 4, .bytes = "MORE" }));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "status=no_space") != null);
    // Extending through setLength allocates too; shrinking always fits.
    try std.testing.expectError(error.NoSpaceLeft, app.setLength(.{ .path = "b", .len = 8 }));
    try std.testing.expect(std.mem.indexOf(u8, world.traceBytes(), "disk.set_length") != null);
    try std.testing.expectEqual(@as(u64, 4), (try app.stat(.{ .path = "b" })).size);
    try app.setLength(.{ .path = "b", .len = 2 });
    try app.setLength(.{ .path = "b", .len = 4 });
    // Overwriting allocated space needs no more of it.
    try app.write(.{ .path = "a", .offset = 0, .bytes = "aaaa" });

    try app.delete(.{ .path = "a" });
    try app.write(.{ .path = "b", .offset = 4, .bytes = "MORE" });
    try disk.control().setFaults(.{});
    try app.write(.{ .path = "c", .offset = 0, .bytes = "CCCC" });
}

test "disk: latency options at the clock's end report ClockOverflow" {
    // A full-range jitter has one more choice than u64 holds.
    {
        var world = try World.init(std.testing.allocator, .{ .seed = 7, .tick_ns = 1 });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{
            .sector_size = 4,
            .min_latency_ns = 1,
            .latency_jitter_ns = std.math.maxInt(u64),
        });
        defer disk.deinit();
        try std.testing.expectError(error.ClockOverflow, disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "abcd" }));
    }

    // The minimum plus a nonzero jitter passes the clock's range. Seeds
    // that draw zero jitter wait out the clock instead.
    var overflowed = false;
    for (1..17) |seed| {
        var world = try World.init(std.testing.allocator, .{ .seed = seed, .tick_ns = 1 });
        defer world.deinit();
        var disk = try SimDisk.init(&world, .{
            .sector_size = 4,
            .min_latency_ns = std.math.maxInt(u64),
            .latency_jitter_ns = 1,
        });
        defer disk.deinit();
        disk.disk().write(.{ .path = "a", .offset = 0, .bytes = "abcd" }) catch |err| {
            try std.testing.expectEqual(error.ClockOverflow, err);
            overflowed = true;
        };
    }
    try std.testing.expect(overflowed);
}
