//! Regression cases from the 0.12 release review.
const std = @import("std");
const mar = @import("marionette");
const Io = std.Io;
const t = std.testing;
const cwd = Io.Dir.cwd();

const Case = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(_: *mar.SimCase(@This())) !void {}
};
const H = mar.Harness(.{ .init = Case.init, .scenario = Case.scenario });
const identity = mar.ReplayIdentity{ .build = "probe", .sut = "probe" };

test "08 changing caller clock settings cannot change saved report" {
    const Host = std.meta.Elem(@TypeOf((mar.ClockOptions{}).hosts));
    var clocks = [_]Host{.{ .offset_ns = 33 }};
    var r = try H.run(t.allocator, .{ .simulate = .{ .clocks = .{ .hosts = &clocks } } });
    defer r.deinit();
    clocks[0].offset_ns = 99;
    const encoded = try mar.ReplayCapsule.encode(t.allocator, &r, identity);
    defer t.allocator.free(encoded);
    var capsule = try mar.ReplayCapsule.decode(t.allocator, encoded);
    defer capsule.deinit();
    var replayed = try H.replay(t.allocator, &capsule, identity);
    defer replayed.deinit();
    try t.expect(replayed == .passed);
}

test "09 replay report owns clocks separately from decoded capsule" {
    var r = try H.run(t.allocator, .{ .simulate = .{ .clocks = .{ .hosts = &.{.{ .offset_ns = 33 }} } } });
    defer r.deinit();
    const encoded = try mar.ReplayCapsule.encode(t.allocator, &r, identity);
    defer t.allocator.free(encoded);
    var capsule = try mar.ReplayCapsule.decode(t.allocator, encoded);
    defer capsule.deinit();
    var replayed = try H.replay(t.allocator, &capsule, identity);
    defer replayed.deinit();
    // Compare while both are live to avoid accessing freed storage.
    try t.expect(replayed.passed.simulate_options.clocks.hosts.ptr != capsule.simulateOptions().clocks.hosts.ptr);
}

test "13 campaign releases the full reached array on name allocation failure" {
    for (0..3) |index| {
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        try t.expectError(error.OutOfMemory, H.campaign(failing.allocator(), .{}, .{ .io = t.io, .cases = 1, .must_reach = &.{ "one", "two" } }));
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "22 invalid decision request preserves the fuzz input" {
    var bytes = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0 };
    var smith: std.testing.Smith = .{ .in = &bytes };
    var w = try mar.World.init(t.allocator, .{ .seed = 0, .decision_source = mar.testing.fuzzDecisions(&smith) });
    defer w.deinit();
    try t.expectError(error.InvalidDecisionRequest, w.chooseU64("bad-name"));
    try t.expectEqual(@as(u64, 1), try w.chooseU64("valid"));
}

test "23 missing network model version must not attest to today's model" {
    var r = try H.run(t.allocator, .{ .simulate = .{ .network = .{ .nodes = 2 } } });
    defer r.deinit();
    const good = try mar.ReplayCapsule.encode(t.allocator, &r, identity);
    defer t.allocator.free(good);
    const model = std.fmt.comptimePrint(",\"model_version\":{d}", .{mar.net.semantic_version});
    const bad = try std.mem.replaceOwned(u8, t.allocator, good, model, "");
    defer t.allocator.free(bad);
    try t.expect(!std.mem.eql(u8, good, bad));
    try t.expectError(error.IncompatibleNetworkModel, mar.ReplayCapsule.decode(t.allocator, bad));
}

const Wake = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn park(io: Io, word: *u32) void {
        io.futexWait(u32, word, 0) catch return;
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = case.env().io();
        var word: u32 = 0;
        var f = try io.concurrent(park, .{ io, &word });
        try io.sleep(.fromNanoseconds(10), .awake);
        io.futexWake(u32, &word, 1);
        f.await(io);
    }
};

test "18 divergent scheduler wake returns a replay diagnostic" {
    const A = mar.Harness(.{ .init = Wake.init, .scenario = Wake.scenario });
    var r = try A.run(t.allocator, .{});
    defer r.deinit();
    const good = try mar.ReplayCapsule.encode(t.allocator, &r, identity);
    defer t.allocator.free(good);
    const bad = try std.mem.replaceOwned(u8, t.allocator, good, "\"site_id\":\"scheduler.wake\"", "\"site_id\":\"scheduler.other\"");
    defer t.allocator.free(bad);
    try t.expect(!std.mem.eql(u8, good, bad));
    var capsule = try mar.ReplayCapsule.decode(t.allocator, bad);
    defer capsule.deinit();
    var replayed = try A.replay(t.allocator, &capsule, identity);
    defer replayed.deinit();
    try t.expect(replayed == .failed and replayed.failed.kind == .replay_diverged);
    try t.expectEqualStrings("scheduler.wake", replayed.failed.replay_divergence.?.actual.?.site_id);
}

fn netWrite(io: Io, s: Io.net.Stream, bytes: []const u8) !usize {
    return try (try io.operate(.{ .net_write = .{ .socket_handle = s.socket.handle, .data = &.{bytes} } })).net_write;
}

test "12 a zero length Unix write is ready even with a full buffer" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .unix_stream_buffer_bytes = 1 });
    const io = sim.env.io();
    const addr = try Io.net.UnixAddress.init("s");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try addr.connect(io);
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    _ = try netWrite(io, client, "a");
    try t.expectEqual(@as(usize, 0), try netWrite(io, client, ""));
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    _ = batch.add(.{ .net_write = .{ .socket_handle = client.socket.handle, .data = &.{""} } });
    try batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromNanoseconds(10), .clock = .awake } });
    try t.expectEqual(@as(usize, 0), try batch.next().?.result.net_write);
}

const Ancillary = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = case.env().io();
        const addr = try Io.net.UnixAddress.init("s");
        var listener = try addr.listen(io, .{});
        defer listener.deinit(io);
        const client = try addr.connect(io);
        defer client.close(io);
        const server = try listener.accept(io);
        defer server.close(io);
        _ = (try io.operate(.{ .net_write = .{ .socket_handle = client.socket.handle, .control = "control", .data = &.{"x"} } })).net_write catch {};
    }
};

test "15 strict mode catches an unsupported ancillary write" {
    const A = mar.Harness(.{ .init = Ancillary.init, .scenario = Ancillary.scenario });
    var r = try A.run(t.allocator, .{ .simulate = .{ .strict_capabilities = true } });
    defer r.deinit();
    try t.expect(r == .failed and r.failed.kind == .unsupported_operation);
}

test "17 invalid control must complete even on full Unix buffer" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .unix_stream_buffer_bytes = 1 });
    const io = sim.env.io();
    const addr = try Io.net.UnixAddress.init("s");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try addr.connect(io);
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    _ = try netWrite(io, client, "a");
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    _ = batch.add(.{ .net_write = .{ .socket_handle = client.socket.handle, .data = &.{"a"}, .control = "control" } });
    try batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromNanoseconds(10), .clock = .awake } });
    try t.expectError(error.Unexpected, batch.next().?.result.net_write);
}

test "04 implicit file mtime agrees with explicit now" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .clocks = .{ .hosts = &.{.{ .offset_ns = 500 }} } });
    const io = sim.env.io();
    const file = try cwd.createFile(io, "x", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "test");
    const written = (try file.stat(io)).mtime.nanoseconds;
    try file.setTimestamps(io, .{ .modify_timestamp = .now, .access_timestamp = .unchanged });
    try t.expectEqual((try file.stat(io)).mtime.nanoseconds, written);
}

test "05 slow host cannot reach deadline on final tick" {
    const end = std.math.maxInt(u64);
    var w = try mar.World.init(t.allocator, .{ .seed = 0, .start_ns = end - 10 });
    defer w.deinit();
    const sim = try w.simulate(.{ .clocks = .{ .hosts = &.{.{ .drift_ppm = -500000 }} } });
    const io = sim.env.io();
    // With no other work, an unrepresentable timeout deadlocks, surfaced as Canceled.
    try t.expectError(error.Canceled, io.sleep(.fromNanoseconds(8), .awake));
}

test "06 fast host reaches deadline despite overflow of single clock sum" {
    const end = std.math.maxInt(u64);
    var w = try mar.World.init(t.allocator, .{ .seed = 0, .start_ns = end - 10 });
    defer w.deinit();
    const sim = try w.simulate(.{ .clocks = .{ .hosts = &.{.{ .drift_ppm = 500000 }} } });
    try sim.env.io().sleep(.fromNanoseconds(12), .awake);
    try t.expectEqual(@as(u64, end - 2), w.now());
}

test "07 repeated equal drift preserves fractional time" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .clocks = .{ .hosts = &.{.{ .drift_ppm = -500000 }} } });
    for (0..40) |_| {
        try sim.control.runFor(1);
        try sim.control.setClockDrift(0, -500000);
    }
    try t.expectEqual(@as(i128, 20), try sim.control.hostClock(0, .awake));
}

test "21 rejected clock mutation leaves clock unchanged on trace OOM" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .clocks = .{ .hosts = &.{.{}} } });
    const old = try sim.control.hostClock(0, .real);
    try w.trace_log.appendNTimes(w.allocator, 0, w.trace_log.capacity - w.trace_log.items.len);
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    w.allocator = failing.allocator();
    defer w.allocator = t.allocator;
    try t.expectError(error.OutOfMemory, sim.control.jumpClock(0, 123));
    try t.expectEqual(old, try sim.control.hostClock(0, .real));
}

test "10 a synced final rename survives older unsynced move" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .disk = .{ .sector_size = 4 } });
    const disk = sim.env.disk;
    try disk.createDir(.{ .path = "d" });
    try disk.write(.{ .path = "old", .offset = 0, .bytes = "DATA" });
    try disk.sync(.{ .path = "old" });
    try disk.syncDir(.{ .path = "." });
    try disk.rename(.{ .old_path = "old", .new_path = "d/tmp" });
    try disk.rename(.{ .old_path = "d/tmp", .new_path = "d/final" });
    try disk.syncDir(.{ .path = "d" });
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    var bytes: [4]u8 = undefined;
    try disk.read(.{ .path = "d/final", .offset = 0, .buffer = &bytes });
    try t.expectEqualStrings("DATA", &bytes);
    try t.expectError(error.FileNotFound, disk.stat(.{ .path = "old" }));
    try t.expectError(error.FileNotFound, disk.stat(.{ .path = "d/tmp" }));
}

test "11 short writes report accepted sectors and advance the stream position" {
    for (0..3) |mode| {
        var w = try mar.World.init(t.allocator, .{ .seed = 0 });
        defer w.deinit();
        const sim = try w.simulate(.{ .disk = .{ .sector_size = 4 } });
        const io = sim.env.io();
        try sim.control.disk.setFaults(.{ .capacity_bytes = 4 });
        const f = try cwd.createFile(io, "x", .{ .read = true });
        defer f.close(io);
        const count = switch (mode) {
            0 => try f.writeStreaming(io, "", &.{"12345"}, 1),
            1 => try f.writeStreaming(io, "12", &.{ "34", "5" }, 1),
            else => try f.writeStreaming(io, "123", &.{"4"}, 2),
        };
        try t.expectEqual(@as(usize, 4), count);
        try t.expectError(error.NoSpaceLeft, f.writeStreaming(io, "", &.{"5"}, 1));
        try sim.control.disk.setFaults(.{});
        try f.writeStreamingAll(io, "X");
        var bytes: [5]u8 = undefined;
        try t.expectEqual(bytes.len, try f.readPositionalAll(io, &bytes, 0));
        try t.expectEqualStrings("1234X", &bytes);
    }
}

test "durable rename protects its prerequisites but leaves later moves and bytes pending" {
    var w = try mar.World.init(t.allocator, .{ .seed = 17 });
    defer w.deinit();
    const sim = try w.simulate(.{ .disk = .{ .sector_size = 4 } });
    const disk = sim.env.disk;
    try disk.createDir(.{ .path = "d" });
    try disk.createDir(.{ .path = "e" });
    try disk.write(.{ .path = "old", .offset = 0, .bytes = "DATA" });
    try disk.write(.{ .path = "d/tmp", .offset = 0, .bytes = "DEAD" });
    try disk.sync(.{ .path = "old" });
    try disk.sync(.{ .path = "d/tmp" });
    try disk.syncDir(.{ .path = "." });
    try disk.syncDir(.{ .path = "d" });
    try disk.rename(.{ .old_path = "old", .new_path = "d/tmp" });
    try disk.write(.{ .path = "d/tmp", .offset = 0, .bytes = "LATE" });
    try disk.rename(.{ .old_path = "d/tmp", .new_path = "e/final" });
    try disk.syncDir(.{ .path = "e" });
    try disk.syncDir(.{ .path = "d" });
    try disk.rename(.{ .old_path = "e/final", .new_path = "e/pending" });
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    var bytes: [4]u8 = undefined;
    try disk.read(.{ .path = "e/final", .offset = 0, .buffer = &bytes });
    try t.expectEqualStrings("DATA", &bytes);
    inline for (.{ "old", "d/tmp", "e/pending" }) |missing|
        try t.expectError(error.FileNotFound, disk.stat(.{ .path = missing }));
}

test "control: synced final rename survives when both moves were fully synced" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .disk = .{ .sector_size = 4 } });
    const disk = sim.env.disk;
    try disk.createDir(.{ .path = "d" });
    try disk.write(.{ .path = "old", .offset = 0, .bytes = "DATA" });
    try disk.sync(.{ .path = "old" });
    try disk.syncDir(.{ .path = "." });
    try disk.rename(.{ .old_path = "old", .new_path = "d/tmp" });
    try disk.rename(.{ .old_path = "d/tmp", .new_path = "d/final" });
    try disk.syncDir(.{ .path = "d" });
    try disk.syncDir(.{ .path = "." });
    try sim.control.disk.crashWith(.lost_write);
    try sim.control.disk.restart();
    var recovered: [4]u8 = undefined;
    try disk.read(.{ .path = "d/final", .offset = 0, .buffer = &recovered });
    try t.expectEqualStrings("DATA", &recovered);
}

test "16 TCP closing after send shutdown still resets unread data" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 2 } });
    const s = (try sim.envForNode(0)).io();
    const c = (try sim.envForNode(1)).io();
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    const addr = mar.AnyNetworkControl.hostIp4(0, 7000);
    var listener = try addr.listen(s, .{});
    defer listener.deinit(s);
    const client = try addr.connect(c, .{ .mode = .stream });
    defer client.close(c);
    const accepted = try listener.accept(s);
    try accepted.shutdown(s, .send);
    try sim.control.runFor(5);
    _ = try netWrite(c, client, "unread");
    try sim.control.runFor(5);
    accepted.close(s);
    try sim.control.runFor(5);
    try t.expectError(error.ConnectionResetByPeer, netWrite(c, client, "next"));
}

test "19 an endpoint packet due under a drop cut stays lost after healing" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 2 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    _ = try sim.control.network.cut(0, 1, .{ .mode = .drop, .duration_ns = 5 });
    try a.send(1, 42);
    try sim.control.runFor(10);
    try t.expect((try b.poll()) == null);
}

test "20 endpoint poll orders messages by effective delivery time including holds" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 3 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    const c = try sim.endpoint(u8, 2);
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    _ = try sim.control.network.cut(0, 2, .{ .mode = .hold, .duration_ns = 10 });
    try a.send(2, 41);
    try sim.control.runFor(2);
    try b.send(2, 42);
    try sim.control.runFor(9);
    try t.expectEqual(@as(u8, 42), (try c.poll()).?.message);
    try t.expectEqual(@as(u8, 41), (try c.poll()).?.message);
    try t.expect((try c.poll()) == null);
}

test "24 endpoint does not retroactively drop a message that arrived before the cut" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 2 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    try a.send(1, 42);
    try sim.control.runFor(2);
    _ = try sim.control.network.cut(0, 1, .{ .mode = .drop, .duration_ns = 5 });
    try t.expectEqual(@as(?u8, 42), if (try b.poll()) |e| e.message else null);
}

test "control: prompt poll loses a packet due under the cut" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 2 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    _ = try sim.control.network.cut(0, 1, .{ .mode = .drop, .duration_ns = 5 });
    try a.send(1, 42);
    try sim.control.runFor(1);
    try t.expect((try b.poll()) == null);
    try sim.control.runFor(9);
    try t.expect((try b.poll()) == null);
}

test "timed endpoint cuts exclude the expiry tick, manual healing preserves prior drops" {
    for ([_]bool{ false, true }) |advance_in_one_jump| {
        var w = try mar.World.init(t.allocator, .{ .seed = 0 });
        defer w.deinit();
        const sim = try w.simulate(.{ .network = .{ .nodes = 2 } });
        const a = try sim.endpoint(u8, 0);
        const b = try sim.endpoint(u8, 1);
        const network = sim.control.network;
        _ = try network.cut(0, 1, .{ .mode = .reject, .duration_ns = 5 });
        for (4..7) |latency| {
            try network.setLatency(.{ .min_latency_ns = latency });
            try a.send(1, @intCast(latency));
        }
        // Raw World advancement leaves timed faults in the registry until poll.
        if (advance_in_one_jump) try w.runFor(7) else try sim.control.runFor(7);
        try t.expectEqual(@as(u8, 5), (try b.poll()).?.message);
        try t.expectEqual(@as(u8, 6), (try b.poll()).?.message);
        const cut = try network.cut(0, 1, .{ .mode = .drop });
        try a.send(1, 7);
        try w.runFor(6);
        try network.healFault(cut);
        try t.expect((try b.poll()) == null);
    }
}

test "lost packets release capacity without a poll, arrivals keep it until consumed" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 2, .path_capacity = 1 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
    _ = try sim.control.network.cut(0, 1, .{ .mode = .drop, .duration_ns = 2 });
    try a.send(1, 1);
    try t.expectError(error.EventQueueFull, a.send(1, 2));
    try w.runFor(2);
    try a.send(1, 3);
    try w.runFor(2);
    try t.expectError(error.EventQueueFull, a.send(1, 4));
    try t.expectEqual(@as(u8, 3), (try b.poll()).?.message);
    try t.expect((try b.poll()) == null);
}

test "overlapping endpoint holds preserve per-path FIFO and release at actual heal time" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .network = .{ .nodes = 3 } });
    const a = try sim.endpoint(u8, 0);
    const b = try sim.endpoint(u8, 1);
    const c = try sim.endpoint(u8, 2);
    const network = sim.control.network;
    try network.setLatency(.{ .min_latency_ns = 1 });
    _ = try network.cut(0, 2, .{ .mode = .hold, .duration_ns = 4 });
    const long = try network.cut(0, 2, .{ .mode = .hold, .duration_ns = 20 });
    try a.send(2, 1);
    try sim.control.runFor(2);
    try a.send(2, 2);
    try b.send(2, 3);
    try sim.control.runFor(4);
    try network.healFault(long);
    try b.send(2, 4);
    try sim.control.runFor(15);
    for ([_]u8{ 3, 1, 2, 4 }) |expected| try t.expectEqual(expected, (try c.poll()).?.message);
    try t.expect((try c.poll()) == null);
}

test "bounded Unix file and socket writes accept only a prefix of a large repeated payload" {
    var w = try mar.World.init(t.allocator, .{ .seed = 0 });
    defer w.deinit();
    const sim = try w.simulate(.{ .unix_stream_buffer_bytes = 5 });
    const io = sim.env.io();
    const addr = try Io.net.UnixAddress.init("s");
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const client = try addr.connect(io);
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    const file: Io.File = .{ .handle = client.socket.handle, .flags = .{ .nonblocking = false } };
    const input: Io.File = .{ .handle = accepted.socket.handle, .flags = .{ .nonblocking = false } };
    const write: Io.Operation = .{ .file_write_streaming = .{
        .file = file,
        .header = "a",
        .data = &.{ "b", "cd" },
        .splat = std.math.maxInt(usize),
    } };
    var storage: [1]Io.Operation.Storage = undefined;
    var batch = Io.Batch.init(&storage);
    defer batch.cancel(io);
    const poll: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
    _ = batch.add(write);
    try batch.awaitConcurrent(io, poll);
    try t.expectEqual(@as(usize, 5), try batch.next().?.result.file_write_streaming);
    _ = batch.add(write);
    try t.expectError(error.Timeout, batch.awaitConcurrent(io, poll));
    var bytes: [5]u8 = undefined;
    try t.expectEqual(bytes.len, try input.readStreaming(io, &.{&bytes}));
    try t.expectEqualStrings("abcdc", &bytes);
    try batch.awaitConcurrent(io, poll);
    try t.expectEqual(@as(usize, 5), try batch.next().?.result.file_write_streaming);
}

test "an arrival already visible on this tick precedes a message released by healing" {
    for ([_]bool{ false, true }) |prompt| {
        var w = try mar.World.init(t.allocator, .{ .seed = 0 });
        defer w.deinit();
        const sim = try w.simulate(.{ .network = .{ .nodes = 3 } });
        const a = try sim.endpoint(u8, 0);
        const b = try sim.endpoint(u8, 1);
        const c = try sim.endpoint(u8, 2);
        try sim.control.network.setLatency(.{ .min_latency_ns = 1 });
        const hold = try sim.control.network.cut(0, 2, .{ .mode = .hold });
        try a.send(2, 1);
        try b.send(2, 2);
        try sim.control.runFor(1);
        if (prompt) try t.expectEqual(@as(u8, 2), (try c.poll()).?.message);
        try sim.control.network.healFault(hold);
        if (!prompt) try t.expectEqual(@as(u8, 2), (try c.poll()).?.message);
        try t.expectEqual(@as(u8, 1), (try c.poll()).?.message);
        try t.expect((try c.poll()) == null);
    }
}
