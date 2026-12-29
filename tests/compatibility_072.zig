//! Serialization fixtures. `fixtures/0.7.1` was captured before the 0.7.2
//! cleanup under the `portable_v1` disk contract and is kept unchanged as
//! historical evidence; `fixtures/0.8.3` is the same scenarios under
//! `portable_v2` revision 2. `fixtures/0.8.3-revision3` preserves those
//! scenarios under the corrected crash ordering. `fixtures/0.10.0` uses
//! disk revision 4 and trace format version 5, whose decision events name
//! their choice site and whose run-end teardown kills say `reason=run_end`. Each change between consecutive sets is classified below.
const std = @import("std");
const mar = @import("marionette");
const examples = @import("examples");

// Synthetic identity makes wire-format comparisons portable. These fixtures
// are comparison data, not permission to replay an artifact across builds.
const identity: mar.ReplayIdentity = .{
    .build = "v0.7.1-format-fixture",
    .sut = "compatibility_072",
    .zig = "fixture",
    .target = "fixture",
    .optimize = "fixture",
};

const Process = struct {
    io: std.Io,
    file: std.Io.File,
    pub fn init(env: mar.Env) !@This() {
        const file = try std.Io.Dir.cwd().createFile(env.io(), "state", .{ .truncate = false, .read = true });
        return .{ .io = env.io(), .file = file };
    }
    pub fn deinit(self: *@This()) void {
        self.file.close(self.io);
    }
};
const App = struct {
    pub fn init(sim: mar.Sim) !@This() {
        _ = try sim.manageProcess(Process, 0, Process.init);
        _ = try sim.manageProcess(Process, 1, Process.init);
        return .{};
    }
    pub fn scenario(case: *mar.SimCase(@This())) !void {
        try case.sim.control.process.kill(0);
        try case.sim.control.process.restart(0);
        try case.control().disk.crash();
        try case.control().disk.restart();
        try case.sim.control.process.restart(0);
        try case.sim.control.process.restart(1);
        try case.control().process.setDynamics(1, .{
            .crash_rate = .{ .numerator = 1, .denominator = 2 },
            .restart_rate = .always(),
        });
        try case.control().runFor(8);
        try case.sim.transitionToLiveness(&.{ 0, 1 });
    }
};

fn fixture(comptime name: []const u8, actual: []const u8) !void {
    // These workloads exercise none of the revision 8 fixes. Compare the
    // complete artifacts with the pinned release after changing only its
    // disk revision, including both compact and pretty JSON.
    const allocator = std.testing.allocator;
    const previous = @embedFile("fixtures/0.13.0/" ++ name);
    const trace = try std.mem.replaceOwned(u8, allocator, previous, "contract=portable_v2 version=7", "contract=portable_v2 version=8");
    defer allocator.free(trace);
    const compact = try std.mem.replaceOwned(u8, allocator, trace, "\"disk_version\":7", "\"disk_version\":8");
    defer allocator.free(compact);
    const current = try std.mem.replaceOwned(u8, allocator, compact, "\"disk_version\": 7", "\"disk_version\": 8");
    defer allocator.free(current);
    try std.testing.expectEqualStrings(current, actual);
}

fn compareArtifacts(comptime name: []const u8, report: *const mar.RunReport) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try mar.writeRunArtifacts(std.testing.allocator, report, .{
        .io = std.testing.io,
        .parent = tmp.dir,
        .name = "run",
        .identity = identity,
        .include_passes = true,
    });
    inline for (.{ "trace.txt", "replay.json", "manifest.json" }) |file| {
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, "run/" ++ file, std.testing.allocator, .limited(1024 * 1024));
        defer std.testing.allocator.free(bytes);
        try fixture(name ++ "-" ++ file, bytes);
    }
}

test "0.7.2 compatibility: managed lifecycle, fault choices and artifact bytes" {
    var report = try mar.runSimCase(.{
        .allocator = std.testing.allocator,
        .seed = 72,
        .name = "managed lifecycle",
        .tags = &.{ "compatibility", "process" },
        .attributes = &.{mar.runAttribute("version", @as(u64, 1))},
        .seed_schedule = &.{.{ .seed = 71, .at = .{ .sim_time_ns = 3 } }},
        .simulate = mar.World.SimulateOptions{ .network = .{ .storage = .shared, .nodes = 2 } },
        .init = App.init,
        .scenario = App.scenario,
        .check_resources = true,
    });
    defer report.deinit();
    try std.testing.expect(report == .passed);
    try compareArtifacts("process", &report);
}

test "0.7.2 compatibility: reduction choices, property identity and artifact bytes" {
    var reduced = try examples.reduction.run(std.testing.allocator, 1234);
    defer reduced.deinit();
    try compareArtifacts("reduced", reduced.report());
}

/// Each portable_v1 expectation that portable_v2 changes, by reason. Event
/// numbers, decision `preceding_event_index` values, and event counts shift
/// with the removed lines; the identity's `disk_version` moves from 1 to 2.
/// Nothing else in the artifacts may differ.
const ClassifiedChange = struct {
    reason: []const u8,
    v1: []const []const u8,
    v2: []const []const u8,
};

const classified_changes = [_]ClassifiedChange{
    .{
        .reason = "the disk contract has a new identity",
        .v1 = &.{"disk.model contract=portable_v1 version=1 sector_size=4096 torn_write=sector_prefix reorder=crash_global_reverse lifecycle=commit_pending"},
        .v2 = &.{"disk.model contract=portable_v2 version=2 sector_size=4096 torn_write=sector_prefix reorder=crash_global_reverse lifecycle=identity_pending"},
    },
    .{
        .reason = "an empty creation is a namespace record, not a zero-length pending write",
        .v1 = &.{
            "disk.crash_write op=2 path=state offset=0 len=0 result=landed",
            "disk.crash pending_writes=1 landed=1 lost=0 torn=0 reordered=0 pending_metadata=1 metadata_kept=1 metadata_lost=0",
        },
        .v2 = &.{"disk.crash pending_writes=0 landed=0 lost=0 torn=0 reordered=0 orphaned=0 pending_metadata=1 metadata_kept=1 metadata_lost=0"},
    },
};

fn traceBodyWithout(
    allocator: std.mem.Allocator,
    trace: []const u8,
    comptime side: enum { v1, v2 },
) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    var iterator = std.mem.splitScalar(u8, trace, '\n');
    next_line: while (iterator.next()) |line| {
        // Strip the event number; renumbering is a consequence, not a change.
        const body = if (std.mem.startsWith(u8, line, "event="))
            line[(std.mem.indexOfScalar(u8, line, ' ') orelse line.len - 1) + 1 ..]
        else
            line;
        for (classified_changes) |change| {
            const declared = switch (side) {
                .v1 => change.v1,
                .v2 => change.v2,
            };
            for (declared) |expected| {
                if (std.mem.eql(u8, body, expected)) continue :next_line;
            }
        }
        try lines.append(allocator, body);
    }
    return lines;
}

fn expectOnlyClassifiedChanges(comptime name: []const u8) !void {
    const allocator = std.testing.allocator;
    var v1 = try traceBodyWithout(allocator, @embedFile("fixtures/0.7.1/" ++ name ++ "-trace.txt"), .v1);
    defer v1.deinit(allocator);
    var v2 = try traceBodyWithout(allocator, @embedFile("fixtures/0.8.3/" ++ name ++ "-trace.txt"), .v2);
    defer v2.deinit(allocator);
    try std.testing.expectEqual(v1.items.len, v2.items.len);
    for (v1.items, v2.items) |old, new| try std.testing.expectEqualStrings(old, new);
}

test "0.8.3 compatibility: portable_v2 changes only classified 0.7.1 expectations" {
    try expectOnlyClassifiedChanges("process");
    try expectOnlyClassifiedChanges("reduced");
}

test "0.8.3 compatibility: a portable_v1 capsule is rejected, not reinterpreted" {
    // The 0.7.1 capsule's trace format version is older too, so decoding
    // already rejects it; the disk-version rejection itself is covered by
    // `replay_capsule.zig`.
    try std.testing.expectError(
        error.UnsupportedReplayVersion,
        mar.ReplayCapsule.decode(std.testing.allocator, @embedFile("fixtures/0.7.1/process-replay.json")),
    );
}

/// These scenarios do not inject read faults. Reversing the model identity,
/// trace-format, and teardown-kill reason changes must reproduce the released
/// bytes exactly.
fn expectClassified010Changes(comptime file: []const u8) !void {
    const allocator = std.testing.allocator;
    const old = @embedFile("fixtures/0.8.3-revision3/" ++ file);
    const current = @embedFile("fixtures/0.10.0/" ++ file);
    const model = try std.mem.replaceOwned(u8, allocator, current, "contract=portable_v2 version=4", "contract=portable_v2 version=3");
    defer allocator.free(model);
    const compact = try std.mem.replaceOwned(u8, allocator, model, "\"disk_version\":4", "\"disk_version\":3");
    defer allocator.free(compact);
    const pretty = try std.mem.replaceOwned(u8, allocator, compact, "\"disk_version\": 4", "\"disk_version\": 3");
    defer allocator.free(pretty);
    // The runner's teardown kills were recorded as manual kills.
    const new = try std.mem.replaceOwned(u8, allocator, pretty, "reason=run_end", "reason=manual");
    defer allocator.free(new);
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(allocator);
    var sites: usize = 0;
    var index: usize = 0;
    while (index < new.len) {
        if (std.mem.startsWith(u8, new[index..], "version=5")) {
            try stripped.appendSlice(allocator, "version=4");
            index += "version=5".len;
            continue;
        }
        // A site field follows a decision event name, in text or JSON-escaped text.
        if (std.mem.startsWith(u8, new[index..], " site=")) {
            const before = stripped.items;
            if (std.mem.endsWith(u8, before, "world.random_int_less_than") or
                std.mem.endsWith(u8, before, "world.random_u64") or
                std.mem.endsWith(u8, before, "world.random_bool"))
            {
                var end = index + " site=".len;
                while (end < new.len and new[end] != ' ' and new[end] != '\n' and new[end] != '\\') end += 1;
                sites += 1;
                index = end;
                continue;
            }
        }
        try stripped.append(allocator, new[index]);
        index += 1;
    }
    try std.testing.expectEqualStrings(old, stripped.items);
    if (std.mem.indexOf(u8, old, "world.random_") != null) try std.testing.expect(sites > 0);
}

test "0.10 compatibility: fixtures change only the trace layout, disk revision, and teardown kills" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            try expectClassified010Changes(name ++ suffix);
        }
    }
}

/// 0.11 removed `legacy_v0`, so the process scenario's two hosts now run
/// `tcp_v1` kernels: the trace gains the `network.model` event and one
/// `tcp.machine_crash` per host at the disk crash, and the options name the
/// model. Nothing else may differ. The reduced scenario has no network.
const classified_011_events = [_][]const u8{
    "network.model semantics=tcp_v1 address_model=per_host_v1 timing=linux mss=1460 send_buffer=65536 receive_buffer=65536",
    "tcp.machine_crash host=0",
    "tcp.machine_crash host=1",
};

const classified_011_options = [_][2][]const u8{
    .{
        \\"network":{"nodes":2,"service_nodes":0,"path_capacity":64,"semantics":"tcp_v1","timing":"linux","tcp":{"send_buffer_bytes":65536,"receive_buffer_bytes":65536,"mss":1460},"model_version":5}
        ,
        \\"network":{"nodes":2,"service_nodes":0,"path_capacity":64}
        ,
    },
    .{
        \\    "network": {
        \\      "nodes": 2,
        \\      "service_nodes": 0,
        \\      "path_capacity": 64,
        \\      "semantics": "tcp_v1",
        \\      "timing": "linux",
        \\      "tcp": {
        \\        "send_buffer_bytes": 65536,
        \\        "receive_buffer_bytes": 65536,
        \\        "mss": 1460
        \\      },
        \\      "model_version": 5
        \\    },
        ,
        \\    "network": {
        \\      "nodes": 2,
        \\      "service_nodes": 0,
        \\      "path_capacity": 64
        \\    },
        ,
    },
};

fn parseDigits(text: []const u8, index: *usize) u64 {
    var value: u64 = 0;
    while (index.* < text.len and std.ascii.isDigit(text[index.*])) : (index.* += 1) {
        value = value * 10 + (text[index.*] - '0');
    }
    return value;
}

/// Undo the 0.11 network change: drop the classified events (in plain or
/// JSON-escaped text), renumber the rest, and shift the event count and
/// each decision's preceding event index to match.
fn withoutClassified011Events(allocator: std.mem.Allocator, current: []const u8) ![]u8 {
    var removed: std.ArrayList(u64) = .empty;
    defer removed.deinit(allocator);
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(allocator);
    var index: usize = 0;
    var next_event: u64 = 0;
    outer: while (index < current.len) {
        if (std.mem.startsWith(u8, current[index..], "event=")) {
            var cursor = index + "event=".len;
            const original = parseDigits(current, &cursor);
            cursor += 1; // the space after the number
            for (classified_011_events) |body| {
                if (!std.mem.startsWith(u8, current[cursor..], body)) continue;
                var after = cursor + body.len;
                if (std.mem.startsWith(u8, current[after..], "\\n")) after += 2 else if (std.mem.startsWith(u8, current[after..], "\n")) after += 1 else continue;
                try removed.append(allocator, original);
                index = after;
                continue :outer;
            }
            try kept.print(allocator, "event={} ", .{next_event});
            next_event += 1;
            index = cursor;
            continue;
        }
        inline for (.{ "\"event_count\":", "\"preceding_event_index\":" }) |key| {
            if (std.mem.startsWith(u8, current[index..], key)) {
                var cursor = index + key.len;
                const value = parseDigits(current, &cursor);
                var shift: u64 = 0;
                for (removed.items) |event| {
                    if (event < value) shift += 1;
                }
                try kept.print(allocator, "{s}{}", .{ key, value - shift });
                index = cursor;
                continue :outer;
            }
        }
        try kept.append(allocator, current[index]);
        index += 1;
    }
    if (removed.items.len != 0 and removed.items.len != classified_011_events.len) return error.TestUnexpectedResult;
    var result = try kept.toOwnedSlice(allocator);
    for (classified_011_options) |pair| {
        const replaced = try std.mem.replaceOwned(u8, allocator, result, pair[0], pair[1]);
        allocator.free(result);
        result = replaced;
    }
    return result;
}

test "0.11 compatibility: fixtures change only the disk revision and the removed legacy network" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            const previous = @embedFile("fixtures/0.10.0-revision5/" ++ name ++ suffix);
            const current = @embedFile("fixtures/0.11.0/" ++ name ++ suffix);
            const model = try std.mem.replaceOwned(u8, std.testing.allocator, current, "contract=portable_v2 version=6", "contract=portable_v2 version=5");
            defer std.testing.allocator.free(model);
            const compact = try std.mem.replaceOwned(u8, std.testing.allocator, model, "\"disk_version\":6", "\"disk_version\":5");
            defer std.testing.allocator.free(compact);
            const pretty = try std.mem.replaceOwned(u8, std.testing.allocator, compact, "\"disk_version\": 6", "\"disk_version\": 5");
            defer std.testing.allocator.free(pretty);
            const network = try withoutClassified011Events(std.testing.allocator, pretty);
            defer std.testing.allocator.free(network);
            try std.testing.expectEqualStrings(previous, network);
        }
    }
}

test "0.13 compatibility: fixtures change only the network model revision" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            const previous = @embedFile("fixtures/0.12.0/" ++ name ++ suffix);
            const current = @embedFile("fixtures/0.13.0/" ++ name ++ suffix);
            const compact = try std.mem.replaceOwned(u8, std.testing.allocator, current, "\"model_version\":7}", "\"model_version\":6}");
            defer std.testing.allocator.free(compact);
            const pretty = try std.mem.replaceOwned(u8, std.testing.allocator, compact, "\"model_version\": 7\n", "\"model_version\": 6\n");
            defer std.testing.allocator.free(pretty);
            try std.testing.expectEqualStrings(previous, pretty);
        }
    }
}

test "0.12 compatibility: fixtures change only the disk and network model versions" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            const previous = @embedFile("fixtures/0.11.0/" ++ name ++ suffix);
            const latest = @embedFile("fixtures/0.12.0/" ++ name ++ suffix);
            const trace = try std.mem.replaceOwned(u8, std.testing.allocator, latest, "contract=portable_v2 version=7", "contract=portable_v2 version=6");
            defer std.testing.allocator.free(trace);
            const disk = try std.mem.replaceOwned(u8, std.testing.allocator, trace, "\"disk_version\":7", "\"disk_version\":6");
            defer std.testing.allocator.free(disk);
            const current = try std.mem.replaceOwned(u8, std.testing.allocator, disk, "\"disk_version\": 7", "\"disk_version\": 6");
            defer std.testing.allocator.free(current);
            const compact = try std.mem.replaceOwned(u8, std.testing.allocator, current, "\"model_version\":6}", "\"model_version\":5}");
            defer std.testing.allocator.free(compact);
            const pretty = try std.mem.replaceOwned(u8, std.testing.allocator, compact, "\"model_version\": 6\n", "\"model_version\": 5\n");
            defer std.testing.allocator.free(pretty);
            try std.testing.expectEqualStrings(previous, pretty);
        }
    }
}

test "0.11 compatibility: disk revision 5 changes only the disk revision" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            const previous = @embedFile("fixtures/0.10.0/" ++ name ++ suffix);
            const current = @embedFile("fixtures/0.10.0-revision5/" ++ name ++ suffix);
            const model = try std.mem.replaceOwned(u8, std.testing.allocator, current, "contract=portable_v2 version=5", "contract=portable_v2 version=4");
            defer std.testing.allocator.free(model);
            const compact = try std.mem.replaceOwned(u8, std.testing.allocator, model, "\"disk_version\":5", "\"disk_version\":4");
            defer std.testing.allocator.free(compact);
            const pretty = try std.mem.replaceOwned(u8, std.testing.allocator, compact, "\"disk_version\": 5", "\"disk_version\": 4");
            defer std.testing.allocator.free(pretty);
            try std.testing.expectEqualStrings(previous, pretty);
        }
    }
}

test "0.8.3 compatibility: unchanged workloads differ only in disk revision" {
    inline for (.{ "process", "reduced" }) |name| {
        inline for (.{ "-trace.txt", "-replay.json", "-manifest.json" }) |suffix| {
            const previous = @embedFile("fixtures/0.8.3/" ++ name ++ suffix);
            const current = @embedFile("fixtures/0.8.3-revision3/" ++ name ++ suffix);
            const model = try std.mem.replaceOwned(u8, std.testing.allocator, current, "contract=portable_v2 version=3", "contract=portable_v2 version=2");
            defer std.testing.allocator.free(model);
            const compact = try std.mem.replaceOwned(u8, std.testing.allocator, model, "\"disk_version\":3", "\"disk_version\":2");
            defer std.testing.allocator.free(compact);
            const pretty = try std.mem.replaceOwned(u8, std.testing.allocator, compact, "\"disk_version\": 3", "\"disk_version\": 2");
            defer std.testing.allocator.free(pretty);
            try std.testing.expectEqualStrings(previous, pretty);
        }
    }
}
