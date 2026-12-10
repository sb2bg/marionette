//! Lightweight seed loops for plain `test` blocks, and fuzz input as a
//! decision source.
//!
//! `Seeds` gives each seed a fresh world and simulation, for tests that drive
//! `std.Io` directly instead of through `mar.Harness`:
//!
//! ```zig
//! var cases = mar.testing.Seeds.init(.{
//!     .allocator = std.testing.allocator,
//!     .count = 32,
//!     .simulate = .{ .network = .{ .nodes = 3 } },
//! });
//! defer cases.deinit();
//! while (try cases.next()) |sim| {
//!     const io = try sim.io(0);
//!     // Test application behavior.
//! }
//! ```

const std = @import("std");

const clock_module = @import("clock.zig");
const env_module = @import("env.zig");
const network_module = @import("network/root.zig");
const seed_module = @import("seed.zig");
const world_module = @import("world.zig");
const World = world_module.World;

/// Iterates `count` consecutive seeds from `first_seed`, building a fresh
/// world and simulation for each. Seed `first_seed + k` is case `k`, so a
/// failing seed reruns with `.rerun = seed`. If the loop body fails, `deinit`
/// prints the seed it stopped at.
pub const Seeds = struct {
    options: Options,
    ordinal: u64 = 0,
    world: ?*World = null,
    current: ?u64 = null,

    pub const Options = struct {
        /// Owns each case's world. `std.testing.allocator` checks every case
        /// for leaks.
        allocator: std.mem.Allocator,
        /// The seed of case 0.
        first_seed: u64 = 0,
        /// How many cases to run. Zero runs none.
        count: u64,
        /// World options other than the seed.
        world: WorldOptions = .{},
        /// Passed to `World.simulate` for every case.
        simulate: World.SimulateOptions = .{},
        /// Partition the cases across isolated workers.
        shard: seed_module.Shard = .{},
        /// Run exactly this seed instead, as a failure reported it.
        rerun: ?u64 = null,
    };

    /// `World.Options` without the per-case seed.
    pub const WorldOptions = struct {
        start_ns: clock_module.Timestamp = 0,
        tick_ns: clock_module.Duration = clock_module.default_tick_ns,
    };

    /// One seed's simulation. Valid until the next call to `next` or
    /// `deinit`.
    pub const Case = struct {
        seed: u64,
        world: *World,
        sim: World.Simulation,

        /// The `std.Io` of one node's logical process. Node 0 is the only
        /// node without a network.
        pub fn io(self: Case, node: network_module.NodeId) !std.Io {
            return (try self.sim.envForNode(node)).io();
        }

        /// The harness-facing control surface.
        pub fn control(self: Case) env_module.SimControl {
            return self.sim.control;
        }
    };

    pub fn init(options: Options) Seeds {
        return .{ .options = options };
    }

    /// Frees the last case. If the loop stopped before its last case, prints
    /// the seed it stopped at.
    pub fn deinit(self: *Seeds) void {
        if (self.current) |seed| {
            std.debug.print(
                "marionette seed loop stopped at seed={}; rerun it with .rerun = {}\n",
                .{ seed, seed },
            );
        }
        self.release();
        self.* = undefined;
    }

    /// Frees the previous case and builds the next, or returns null when
    /// every case has run.
    pub fn next(self: *Seeds) !?Case {
        self.release();
        const seed = (try self.nextSeed()) orelse return null;

        const world = try self.options.allocator.create(World);
        errdefer self.options.allocator.destroy(world);
        world.* = try World.init(self.options.allocator, .{
            .seed = seed,
            .start_ns = self.options.world.start_ns,
            .tick_ns = self.options.world.tick_ns,
        });
        errdefer world.deinit();
        const sim = try world.simulate(self.options.simulate);

        self.world = world;
        self.current = seed;
        return .{ .seed = seed, .world = world, .sim = sim };
    }

    fn nextSeed(self: *Seeds) !?u64 {
        if (self.options.rerun) |seed| {
            if (self.ordinal > 0) return null;
            self.ordinal = 1;
            return seed;
        }
        try self.options.shard.validate();
        const index = self.options.shard.caseIndex(self.options.count, self.ordinal) orelse return null;
        self.ordinal += 1;
        return self.options.first_seed +% index;
    }

    fn release(self: *Seeds) void {
        self.current = null;
        const world = self.world orelse return;
        world.deinit();
        self.options.allocator.destroy(world);
        self.world = null;
    }
};

test "Seeds: one fresh world per consecutive seed" {
    var cases = Seeds.init(.{ .allocator = std.testing.allocator, .first_seed = 40, .count = 3 });
    defer cases.deinit();
    var seen: [3]u64 = undefined;
    var count: usize = 0;
    while (try cases.next()) |case| {
        var expected: [32]u8 = undefined;
        const init_event = try std.fmt.bufPrint(&expected, "world.init seed={} ", .{case.seed});
        try std.testing.expect(std.mem.indexOf(u8, case.world.traceBytes(), init_event) != null);
        seen[count] = case.seed;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualSlices(u64, &.{ 40, 41, 42 }, &seen);
}

test "Seeds: a shard runs its share of the cases and a rerun runs one seed" {
    var shard = Seeds.init(.{ .allocator = std.testing.allocator, .first_seed = 10, .count = 5, .shard = .{ .index = 1, .count = 2 } });
    defer shard.deinit();
    try std.testing.expectEqual(@as(u64, 11), (try shard.next()).?.seed);
    try std.testing.expectEqual(@as(u64, 13), (try shard.next()).?.seed);
    try std.testing.expectEqual(null, try shard.next());

    var rerun = Seeds.init(.{ .allocator = std.testing.allocator, .count = 5, .rerun = 99 });
    defer rerun.deinit();
    try std.testing.expectEqual(@as(u64, 99), (try rerun.next()).?.seed);
    try std.testing.expectEqual(null, try rerun.next());
}

/// A decision source that draws every simulator choice from `std.testing.fuzz`
/// input, so coverage-guided fuzzing steers scheduling, faults, and random
/// draws. Each choice site hashes its id, so the fuzzer tells sites apart.
/// `Harness.runFuzzInput` uses it; the smith must outlive the run.
pub fn fuzzDecisions(smith: *std.testing.Smith) World.DecisionSource {
    return .{ .ptr = smith, .vtable = &smith_vtable };
}

const smith_vtable: World.DecisionSource.VTable = .{
    .scalar = smithScalar,
    .bytes = smithBytes,
};

fn siteHash(site_id: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0x6d61_7269_6f6e, site_id));
}

fn smithScalar(ptr: *anyopaque, site_id: []const u8, alternatives: @import("decision.zig").Alternatives) u64 {
    const smith: *std.testing.Smith = @ptrCast(@alignCast(ptr));
    const hash = siteHash(site_id);
    return switch (alternatives) {
        .any_u64, .bytes => smith.valueWithHash(u64, hash),
        .boolean => @intFromBool(smith.valueWithHash(bool, hash)),
        .unsigned_less_than => |bounded| smith.valueRangeLessThanWithHash(u64, 0, bounded.less_than, hash),
    };
}

fn smithBytes(ptr: *anyopaque, site_id: []const u8, buffer: []u8) void {
    const smith: *std.testing.Smith = @ptrCast(@alignCast(ptr));
    smith.bytesWithHash(buffer, siteHash(site_id));
}
