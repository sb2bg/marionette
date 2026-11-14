//! Targeted throughput workloads; the same source builds against the parent
//! revision so optimizations can be compared without changing their workload.
const std = @import("std");
const builtin = @import("builtin");
const mar = @import("marionette");
const seed: u64 = 0xC0FFEE;

const Totals = struct {
    elapsed_ns: i96 = 0,
    samples: usize = 0,
    events: u64 = 0,
    decisions: usize = 0,
    trace_bytes: usize = 0,
    trace_digest: u64 = 0,
    attempts: usize = 0,

    fn add(self: *Totals, report: *const mar.RunReport) void {
        const trace, const events, const tape = switch (report.*) {
            .passed => |v| .{ v.trace, v.event_count, v.decision_tape },
            .failed => |v| .{ v.first_trace, v.first_event_count, v.decision_tape },
        };
        self.events += events;
        self.decisions += tape.entries.len;
        self.trace_bytes += trace.len;
        self.trace_digest = std.hash.Wyhash.hash(self.trace_digest, trace);
    }
};

const Tasks = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        const io = case.env().io();
        var futures: [8]std.Io.Future(anyerror!void) = undefined;
        var spawned: usize = 0;
        defer for (futures[0..spawned]) |*future| future.cancel(io) catch {};
        for (&futures) |*future| {
            future.* = try std.Io.concurrent(io, worker, .{io});
            spawned += 1;
        }
        for (&futures) |*future| try future.await(io);
    }
    fn worker(io: std.Io) anyerror!void {
        for (0..128) |_| try std.Io.sleep(io, .fromNanoseconds(1), .awake);
    }
};

const Trace = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        for (0..256) |i| try case.control().world.record("app.payload index={} text={s}", .{
            i, "ordinary_text_with_a_long_unescaped_span_0123456789_abcdefghijklmnopqrstuvwxyz and=escaped%bytes",
        });
    }
};

const Repeated = struct {
    fn init(_: mar.Sim) @This() {
        return .{};
    }
    fn scenario(case: *mar.SimCase(@This())) !void {
        var a: u64 = 0;
        var b: u64 = 0;
        for (0..256) |_| {
            a +%= try case.control().world.chooseIntLessThan("repeat.a", u64, 100);
            b +%= try case.control().world.chooseIntLessThan("repeat.b", u64, 100);
            _ = try case.control().world.chooseIntLessThan("repeat.telemetry", u64, 100);
            _ = try case.control().world.chooseIntLessThan("repeat.noise", u64, 100);
        }
        if (a > 0 and b > 0) return error.PlantedFailure;
    }
};

fn config(comptime App: type, allocator: std.mem.Allocator, value: u64) @TypeOf(.{
    .allocator = allocator,
    .seed = value,
    .simulate = mar.World.SimulateOptions{},
    .init = App.init,
    .scenario = App.scenario,
}) {
    return .{ .allocator = allocator, .seed = value, .simulate = mar.World.SimulateOptions{}, .init = App.init, .scenario = App.scenario };
}

fn measure(init: std.process.Init, comptime App: type, samples: usize) !Totals {
    var warm = try mar.runSimCase(config(App, init.gpa, seed));
    warm.deinit();
    var totals: Totals = .{ .samples = samples };
    const start = std.Io.Clock.awake.now(init.io).nanoseconds;
    for (0..samples) |i| {
        var report = try mar.runSimCase(config(App, init.gpa, seed + i));
        defer report.deinit();
        if (report != .passed) return error.UnexpectedFailure;
        totals.add(&report);
    }
    totals.elapsed_ns = std.Io.Clock.awake.now(init.io).nanoseconds - start;
    return totals;
}

fn reduction(init: std.process.Init) !Totals {
    var warm = try mar.reduceSimCase(config(Repeated, init.gpa, seed), .{});
    warm.deinit();
    var totals: Totals = .{ .samples = 128 };
    const start = std.Io.Clock.awake.now(init.io).nanoseconds;
    for (0..totals.samples) |i| {
        var result = try mar.reduceSimCase(config(Repeated, init.gpa, seed + i), .{});
        defer result.deinit();
        if (!result.one_minimal or result.remaining_groups != 2) return error.UnexpectedReduction;
        totals.attempts += result.attempts;
        totals.add(result.report());
    }
    totals.elapsed_ns = std.Io.Clock.awake.now(init.io).nanoseconds - start;
    return totals;
}

pub fn main(init: std.process.Init) !void {
    const result = .{
        .zig = builtin.zig_version_string,
        .target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
        .optimize = @tagName(builtin.mode),
        .tasks = try measure(init, Tasks, 512),
        .trace = try measure(init, Trace, 4096),
        .long_reduction = try reduction(init),
    };
    const bytes = try std.json.Stringify.valueAlloc(init.gpa, result, .{});
    defer init.gpa.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
