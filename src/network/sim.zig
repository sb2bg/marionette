//! Deterministic network fault core and simulation runtimes.

const std = @import("std");

const clock_module = @import("../clock.zig");
const control_module = @import("control.zig");
const endpoint_module = @import("endpoint.zig");
const env_module = @import("../env.zig");
const faults_module = @import("faults.zig");
const Fabric = @import("fabric.zig");
const tcp_module = @import("tcp.zig");
const udp_module = @import("udp.zig");
const types = @import("types.zig");
const World = @import("../world.zig").World;

pub const Fault = faults_module.Fault;
pub const FaultOptions = faults_module.FaultOptions;
pub const DegradeOptions = faults_module.DegradeOptions;

const AnyNetworkControl = control_module.AnyNetworkControl;
const ControlError = control_module.ControlError;
const Endpoint = endpoint_module.Endpoint;
const NetworkClogOptions = types.NetworkClogOptions;
const NetworkError = types.NetworkError;
const NetworkFaultOptions = types.NetworkFaultOptions;
const NetworkLatencyOptions = types.NetworkLatencyOptions;
const NetworkLossOptions = types.NetworkLossOptions;
const NetworkPartitionDynamicsOptions = types.NetworkPartitionDynamicsOptions;
const NodeId = types.NodeId;
const SimNetworkOptions = types.SimNetworkOptions;
const validateRate = types.validateRate;

const AutoSchedule = union(enum) {
    pending,
    beyond_clock,
    at: clock_module.Timestamp,
};

/// Scheduler-facing notification sent when a harness mutation (a clog, an
/// unclog, a fault change) may make waiting socket readers ready.
pub const StreamWaitObserver = struct {
    ptr: *anyopaque,
    wake: *const fn (*anyopaque) void,

    fn notify(self: StreamWaitObserver) void {
        self.wake(self.ptr);
    }
};

const SharedRuntime = struct {
    world: *World,
    process_count: usize,
    service_node_count: usize,
    path_capacity: usize,
    faults: NetworkFaultOptions,
    links: []Link,
    down_nodes: []bool,
    typed_runtimes: std.ArrayList(TypedRuntimeEntry) = .empty,
    stream_wait_observer: ?StreamWaitObserver = null,
    auto_partitioned_node: ?NodeId = null,
    auto_partition_changed_at_ns: clock_module.Timestamp = 0,
    auto_partition_schedule: AutoSchedule = .pending,
    last_fault_evolution_ns: clock_module.Timestamp = 0,
    semantics: types.Semantics,
    address_model: types.AddressModel,
    registry: faults_module.Registry,
    fabric: Fabric,
    tcp: *tcp_module.Engine,
    udp: ?udp_module.Engine = null,
    /// Fault mirroring the automatic partition under `tcp_v1`.
    auto_partition_fault: ?u64 = null,

    const Link = struct {
        manual_enabled: bool = true,
        auto_enabled: bool = true,
        /// A drop or reject fault handle covers this path.
        fault_blocked: bool = false,
        clogged_until: clock_module.Timestamp = 0,
        auto_clog_schedule: AutoSchedule = .pending,
        /// Fault handles mirroring `setLink` and clogs under `tcp_v1`.
        link_fault: ?u64 = null,
        clog_fault: ?u64 = null,

        fn enabled(self: Link) bool {
            return self.manual_enabled and self.auto_enabled and !self.fault_blocked;
        }
    };

    fn init(world: *World, options: SimNetworkOptions) !*SharedRuntime {
        const service_node_count = try validateTopology(options.nodes, options.service_nodes, options.path_capacity);
        try options.validateModel();

        const runtime = try world.allocator.create(SharedRuntime);
        errdefer world.allocator.destroy(runtime);

        const path_count = options.nodes * options.nodes;
        const links = try world.allocator.alloc(Link, path_count);
        errdefer world.allocator.free(links);
        const down_nodes = try world.allocator.alloc(bool, options.nodes);
        errdefer world.allocator.free(down_nodes);

        @memset(links, .{});
        @memset(down_nodes, false);

        runtime.* = .{
            .world = world,
            .process_count = options.nodes,
            .service_node_count = service_node_count,
            .path_capacity = options.path_capacity,
            .faults = .{ .min_latency_ns = world.clock().tick_ns },
            .links = links,
            .down_nodes = down_nodes,
            .auto_partition_changed_at_ns = world.now(),
            .last_fault_evolution_ns = world.now(),
            .semantics = options.semantics,
            .address_model = options.resolvedAddressModel(),
            .registry = .init(world.allocator, options.nodes),
            .fabric = undefined,
            .tcp = undefined,
        };
        errdefer runtime.registry.deinit();
        const engine = try world.allocator.create(tcp_module.Engine);
        errdefer world.allocator.destroy(engine);
        runtime.fabric = .{
            .world = world,
            .nodes = options.nodes,
            .down_nodes = runtime.down_nodes,
            .registry = &runtime.registry,
            .faults = &runtime.faults,
        };
        engine.* = try tcp_module.Engine.init(world.allocator, &runtime.fabric, .{
            .timing = tcp_module.Timing.forProfile(options.timing),
            .send_buffer_bytes = options.tcp.send_buffer_bytes,
            .receive_buffer_bytes = options.tcp.receive_buffer_bytes,
            .mss = options.tcp.mss,
        });
        runtime.tcp = engine;
        errdefer engine.deinit();
        if (options.udp) |udp| runtime.udp = .{ .fabric = &runtime.fabric, .options = udp };
        try world.record("network.model semantics={s} address_model={s} timing={s} mss={} send_buffer={} receive_buffer={}", .{
            @tagName(options.semantics),
            @tagName(runtime.address_model),
            @tagName(options.timing),
            options.tcp.mss,
            options.tcp.send_buffer_bytes,
            options.tcp.receive_buffer_bytes,
        });
        if (options.udp) |udp| try world.record("udp.model receive_bytes={} receive_packets={} max_in_flight={} duplicate_rate={}/{}", .{
            udp.receive_buffer_bytes,     udp.receive_queue_packets,      udp.max_in_flight,
            udp.duplicate_rate.numerator, udp.duplicate_rate.denominator,
        });
        // Publish the teardown only once all fallible setup has succeeded.
        try world.registerTeardown(runtime, deinitSharedRuntime);
        return runtime;
    }

    const TypedRuntimeEntry = struct {
        payload_name: []const u8,
        ptr: *anyopaque,
        settle: *const fn (*anyopaque) ControlError!void,
    };

    fn deinit(self: *SharedRuntime, allocator: std.mem.Allocator) void {
        if (self.udp) |*udp| udp.deinit();
        self.tcp.deinit();
        allocator.destroy(self.tcp);
        self.fabric.deinit();
        self.registry.deinit();
        self.typed_runtimes.deinit(allocator);
        allocator.free(self.links);
        allocator.free(self.down_nodes);
        self.* = undefined;
    }

    fn control(self: *SharedRuntime) AnyNetworkControl {
        return .{ .ptr = self, .vtable = &shared_control_vtable };
    }

    fn typedRuntime(self: *SharedRuntime, comptime Payload: type) ?*TypedRuntime(Payload) {
        const payload_name = @typeName(Payload);
        for (self.typed_runtimes.items) |entry| {
            if (std.mem.eql(u8, entry.payload_name, payload_name)) {
                return @ptrCast(@alignCast(entry.ptr));
            }
        }
        return null;
    }

    fn registerTypedRuntime(self: *SharedRuntime, comptime Payload: type, ptr: *TypedRuntime(Payload)) !void {
        std.debug.assert(self.typedRuntime(Payload) == null);
        try self.typed_runtimes.append(self.world.allocator, .{
            .payload_name = @typeName(Payload),
            .ptr = ptr,
            .settle = TypedRuntime(Payload).settle,
        });
    }

    fn unregisterTypedRuntime(self: *SharedRuntime, comptime Payload: type) void {
        const payload_name = @typeName(Payload);
        for (self.typed_runtimes.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.payload_name, payload_name)) {
                _ = self.typed_runtimes.swapRemove(index);
                return;
            }
        }
    }

    fn wakeStreamWaiters(self: *SharedRuntime) void {
        if (self.stream_wait_observer) |observer| observer.notify();
    }

    fn pathIndex(self: *const SharedRuntime, from: NodeId, to: NodeId) NetworkError!usize {
        try self.validateNode(from);
        try self.validateNode(to);
        return @as(usize, from) * self.process_count + @as(usize, to);
    }

    fn validateNode(self: *const SharedRuntime, node: NodeId) NetworkError!void {
        if (@as(usize, node) >= self.process_count) return error.InvalidNode;
    }

    fn validateNodes(self: *const SharedRuntime, nodes: []const NodeId) NetworkError!void {
        for (nodes) |node| try self.validateNode(node);
    }

    fn validatePositiveTickDuration(self: *const SharedRuntime, duration_ns: clock_module.Duration) NetworkError!void {
        if (duration_ns == 0) return error.InvalidDuration;
        if (duration_ns % self.world.clock().tick_ns != 0) return error.DurationNotTickAligned;
    }

    fn validateFaultLatency(self: *const SharedRuntime, faults: NetworkFaultOptions) NetworkError!void {
        const tick_ns = self.world.clock().tick_ns;
        if (faults.min_latency_ns % tick_ns != 0) return error.DurationNotTickAligned;
        if (faults.latency_jitter_ns % tick_ns != 0) return error.DurationNotTickAligned;
        if (std.math.maxInt(clock_module.Duration) - faults.min_latency_ns < faults.latency_jitter_ns) {
            return error.ClockOverflow;
        }
    }

    fn validateTickAlignedDuration(self: *const SharedRuntime, duration_ns: clock_module.Duration) NetworkError!void {
        if (duration_ns % self.world.clock().tick_ns != 0) return error.DurationNotTickAligned;
    }

    fn validateClogs(self: *const SharedRuntime, options: NetworkClogOptions) !void {
        try validateRate(options.path_clog_rate);
        if (options.path_clog_rate.numerator > 0) {
            try self.validatePositiveTickDuration(options.path_clog_duration_ns);
        } else if (options.path_clog_duration_ns != 0 and options.path_clog_duration_ns % self.world.clock().tick_ns != 0) {
            return error.DurationNotTickAligned;
        }
    }

    fn validatePartitionDynamics(self: *const SharedRuntime, options: NetworkPartitionDynamicsOptions) !void {
        try validateRate(options.partition_rate);
        try validateRate(options.unpartition_rate);
        try self.validateTickAlignedDuration(options.partition_stability_min_ns);
        try self.validateTickAlignedDuration(options.unpartition_stability_min_ns);
    }

    fn setLossiness(self: *SharedRuntime, options: NetworkLossOptions) !void {
        try validateRate(options.drop_rate);
        self.faults.drop_rate = options.drop_rate;
        try self.world.record(
            "network.lossiness drop_rate={}/{}",
            .{ options.drop_rate.numerator, options.drop_rate.denominator },
        );
    }

    fn setLatency(self: *SharedRuntime, options: NetworkLatencyOptions) !void {
        var faults = self.faults;
        faults.min_latency_ns = options.min_latency_ns;
        faults.latency_jitter_ns = options.latency_jitter_ns;
        try self.validateFaultLatency(faults);
        self.faults.min_latency_ns = options.min_latency_ns;
        self.faults.latency_jitter_ns = options.latency_jitter_ns;
        try self.world.record(
            "network.latency min_latency_ns={} latency_jitter_ns={}",
            .{ options.min_latency_ns, options.latency_jitter_ns },
        );
    }

    fn setClogs(self: *SharedRuntime, options: NetworkClogOptions) !void {
        try self.validateClogs(options);
        self.faults.path_clog_rate = options.path_clog_rate;
        self.faults.path_clog_duration_ns = options.path_clog_duration_ns;
        self.clearAutoClogSchedules();
        try self.world.record(
            "network.clog_faults path_clog_rate={}/{} path_clog_duration_ns={}",
            .{ options.path_clog_rate.numerator, options.path_clog_rate.denominator, options.path_clog_duration_ns },
        );
    }

    fn setPartitionDynamics(self: *SharedRuntime, options: NetworkPartitionDynamicsOptions) !void {
        try self.validatePartitionDynamics(options);
        self.faults.partition_rate = options.partition_rate;
        self.faults.unpartition_rate = options.unpartition_rate;
        self.faults.partition_stability_min_ns = options.partition_stability_min_ns;
        self.faults.unpartition_stability_min_ns = options.unpartition_stability_min_ns;
        self.auto_partition_schedule = .pending;
        try self.world.record(
            "network.partition_dynamics partition_rate={}/{} unpartition_rate={}/{} partition_stability_min_ns={} unpartition_stability_min_ns={}",
            .{
                options.partition_rate.numerator,
                options.partition_rate.denominator,
                options.unpartition_rate.numerator,
                options.unpartition_rate.denominator,
                options.partition_stability_min_ns,
                options.unpartition_stability_min_ns,
            },
        );
    }

    /// Freeze arrivals under the old conditions before changing any link,
    /// hold, partition or destination. The registry still contains timed
    /// faults here, so a long advance can resolve packets on either side
    /// of an expiry without adding a scheduler tick for every packet.
    fn settleArrivals(self: *SharedRuntime) ControlError!void {
        if (self.udp) |*udp| udp.pump();
        for (self.typed_runtimes.items) |runtime| try runtime.settle(runtime.ptr);
    }

    fn setNode(self: *SharedRuntime, node: NodeId, up: bool) !void {
        try self.validateNode(node);
        try self.settleArrivals();
        self.down_nodes[@intCast(node)] = !up;
        try self.world.record("network.node node={} up={}", .{ node, up });
    }

    fn setLink(self: *SharedRuntime, from: NodeId, to: NodeId, enabled: bool) !void {
        const index = try self.pathIndex(from, to);
        try self.settleArrivals();
        const link = &self.links[index];
        link.manual_enabled = enabled;
        try self.world.record("network.link from={} to={} enabled={}", .{ from, to, enabled });
        if (!enabled and link.link_fault == null) {
            link.link_fault = try self.addPathFault(.link, .{}, index, null);
        } else if (enabled) {
            if (link.link_fault) |id| {
                link.link_fault = null;
                try self.removeFault(id, "link_enabled");
            }
        }
    }

    // ------------------------------------------------------------------
    // Fault handles.

    fn validateFaultOptions(self: *const SharedRuntime, options: FaultOptions) !void {
        if (options.duration_ns) |duration| try self.validatePositiveTickDuration(duration);
        try self.validateTickAlignedDuration(options.delay_ns);
        if (options.mode != .slow and options.delay_ns != 0) return error.InvalidDuration;
    }

    fn untilFor(self: *const SharedRuntime, duration_ns: ?clock_module.Duration) !?clock_module.Timestamp {
        const duration = duration_ns orelse return null;
        return try addTimestamp(self.world.now(), duration);
    }

    /// Consume `paths`, including when registration or recording fails.
    fn commitFault(
        self: *SharedRuntime,
        kind: faults_module.FaultKind,
        mode: faults_module.FaultMode,
        paths: std.DynamicBitSetUnmanaged,
        until_ns: ?clock_module.Timestamp,
        extra: struct {
            delay_ns: clock_module.Duration = 0,
            jitter_ns: clock_module.Duration = 0,
            drop_rate: env_module.BuggifyRate = .never(),
        },
    ) !Fault {
        const active = try self.registry.add(.{
            .id = 0,
            .kind = kind,
            .mode = mode,
            .delay_ns = extra.delay_ns,
            .jitter_ns = extra.jitter_ns,
            .drop_rate = extra.drop_rate,
            .until_ns = until_ns,
            .paths = paths,
        });
        const handle = active.handle();
        const path_count = active.pathCount();
        errdefer _ = self.registry.remove(handle.id);
        try self.world.record(
            "network.fault fault={} kind={s} mode={s} paths={} delay_ns={} until_ns={}",
            .{ handle.id, @tagName(kind), @tagName(mode), path_count, extra.delay_ns, until_ns orelse 0 },
        );
        self.registryChanged();
        return handle;
    }

    fn addPathFault(
        self: *SharedRuntime,
        kind: faults_module.FaultKind,
        options: FaultOptions,
        index: usize,
        until_ns: ?clock_module.Timestamp,
    ) !u64 {
        var paths = try self.registry.emptyPaths();
        paths.set(index);
        const fault = try self.commitFault(kind, options.mode, paths, until_ns, .{ .delay_ns = options.delay_ns });
        return fault.id;
    }

    fn removeFault(self: *SharedRuntime, id: u64, reason: []const u8) !void {
        if (!self.registry.remove(id)) return;
        try self.world.record("network.fault_heal fault={} reason={s}", .{ id, reason });
        self.registryChanged();
    }

    /// Recompute fault-derived link flags and let waiting traffic observe
    /// the change.
    fn registryChanged(self: *SharedRuntime) void {
        for (self.links, 0..) |*link, index| link.fault_blocked = self.registry.blocks(index);
        self.tcp.faultsChanged();
        if (self.udp) |*udp| udp.faultsChanged();
        self.wakeStreamWaiters();
    }

    fn partitionGroups(self: *SharedRuntime, left: []const NodeId, right: []const NodeId, options: FaultOptions) !Fault {
        try self.validateNodes(left);
        try self.validateNodes(right);
        try self.validateFaultOptions(options);
        try self.settleArrivals();
        try self.world.record("network.partition left_count={} right_count={}", .{ left.len, right.len });
        var paths = try self.registry.emptyPaths();
        var paths_owned = true;
        errdefer if (paths_owned) paths.deinit(self.world.allocator);
        for (left) |from| {
            for (right) |to| {
                if (from == to) continue;
                paths.set(try self.pathIndex(from, to));
                paths.set(try self.pathIndex(to, from));
            }
        }
        const until = try self.untilFor(options.duration_ns);
        paths_owned = false;
        return self.commitFault(.partition, options.mode, paths, until, .{ .delay_ns = options.delay_ns });
    }

    fn isolate(self: *SharedRuntime, node: NodeId, options: FaultOptions) !Fault {
        try self.validateNode(node);
        try self.validateFaultOptions(options);
        try self.settleArrivals();
        var paths = try self.registry.emptyPaths();
        var paths_owned = true;
        errdefer if (paths_owned) paths.deinit(self.world.allocator);
        for (0..self.process_count) |other_index| {
            if (other_index == node) continue;
            const other: NodeId = @intCast(other_index);
            paths.set(try self.pathIndex(node, other));
            paths.set(try self.pathIndex(other, node));
        }
        const until = try self.untilFor(options.duration_ns);
        paths_owned = false;
        return self.commitFault(.isolate, options.mode, paths, until, .{ .delay_ns = options.delay_ns });
    }

    fn cut(self: *SharedRuntime, from: NodeId, to: NodeId, options: FaultOptions) !Fault {
        const index = try self.pathIndex(from, to);
        try self.validateFaultOptions(options);
        try self.settleArrivals();
        var paths = try self.registry.emptyPaths();
        var paths_owned = true;
        errdefer if (paths_owned) paths.deinit(self.world.allocator);
        paths.set(index);
        const until = try self.untilFor(options.duration_ns);
        paths_owned = false;
        return self.commitFault(.cut, options.mode, paths, until, .{ .delay_ns = options.delay_ns });
    }

    fn degrade(self: *SharedRuntime, from: NodeId, to: NodeId, options: DegradeOptions) !Fault {
        const index = try self.pathIndex(from, to);
        try validateRate(options.drop_rate);
        try self.validateTickAlignedDuration(options.delay_ns);
        try self.validateTickAlignedDuration(options.jitter_ns);
        if (options.duration_ns) |duration| try self.validatePositiveTickDuration(duration);
        var paths = try self.registry.emptyPaths();
        var paths_owned = true;
        errdefer if (paths_owned) paths.deinit(self.world.allocator);
        paths.set(index);
        const until = try self.untilFor(options.duration_ns);
        paths_owned = false;
        return self.commitFault(.degrade, .slow, paths, until, .{
            .delay_ns = options.delay_ns,
            .jitter_ns = options.jitter_ns,
            .drop_rate = options.drop_rate,
        });
    }

    fn healFault(self: *SharedRuntime, fault: Fault) !void {
        if (self.registry.find(fault.id) == null) return error.FaultNotActive;
        try self.settleArrivals();
        for (self.links) |*link| {
            if (link.link_fault == fault.id) {
                link.link_fault = null;
                link.manual_enabled = true;
            }
            if (link.clog_fault == fault.id) {
                link.clog_fault = null;
                link.clogged_until = 0;
                link.auto_clog_schedule = .pending;
            }
        }
        if (self.auto_partition_fault == fault.id) {
            self.auto_partition_fault = null;
            self.clearAutoPartitionLinks();
            self.auto_partitioned_node = null;
            self.auto_partition_changed_at_ns = self.world.now();
            self.auto_partition_schedule = .pending;
        }
        try self.removeFault(fault.id, "healed");
    }

    fn expireRegistryFaults(self: *SharedRuntime) !void {
        const now_ns = self.world.now();
        var index: usize = 0;
        var changed = false;
        while (index < self.registry.faults.items.len) {
            const fault = &self.registry.faults.items[index];
            const until = fault.until_ns orelse {
                index += 1;
                continue;
            };
            if (until > now_ns) {
                index += 1;
                continue;
            }
            const id = fault.id;
            for (self.links) |*link| {
                if (link.clog_fault == id) link.clog_fault = null;
            }
            fault.paths.deinit(self.world.allocator);
            _ = self.registry.faults.orderedRemove(index);
            try self.world.record("network.fault_heal fault={} reason=expired", .{id});
            changed = true;
        }
        if (changed) self.registryChanged();
    }

    fn mirrorClog(self: *SharedRuntime, index: usize, kind: faults_module.FaultKind) !void {
        const link = &self.links[index];
        if (link.clog_fault) |previous| {
            link.clog_fault = null;
            if (self.registry.remove(previous)) {
                try self.world.record("network.fault_heal fault={} reason=replaced", .{previous});
            }
        }
        link.clog_fault = try self.addPathFault(kind, .{ .mode = .hold }, index, link.clogged_until);
    }

    fn unmirrorClog(self: *SharedRuntime, index: usize, reason: []const u8) !void {
        const link = &self.links[index];
        const id = link.clog_fault orelse return;
        link.clog_fault = null;
        try self.removeFault(id, reason);
    }

    fn clog(self: *SharedRuntime, from: NodeId, to: NodeId, duration_ns: clock_module.Duration) !void {
        try self.validatePositiveTickDuration(duration_ns);
        if (std.math.maxInt(clock_module.Timestamp) - self.world.now() < duration_ns) {
            return error.ClockOverflow;
        }

        const until = self.world.now() + duration_ns;
        const link = &self.links[try self.pathIndex(from, to)];
        try self.settleArrivals();
        link.clogged_until = @max(link.clogged_until, until);
        link.auto_clog_schedule = .pending;
        try self.world.record(
            "network.clog from={} to={} duration_ns={} until_ns={}",
            .{ from, to, duration_ns, link.clogged_until },
        );
        try self.mirrorClog(try self.pathIndex(from, to), .clog);
    }

    fn unclog(self: *SharedRuntime, from: NodeId, to: NodeId) !void {
        const link = &self.links[try self.pathIndex(from, to)];
        const active = link.clogged_until > self.world.now();
        try self.settleArrivals();
        link.clogged_until = 0;
        link.auto_clog_schedule = .pending;
        try self.world.record("network.unclog from={} to={} active={}", .{ from, to, active });
        try self.unmirrorClog(try self.pathIndex(from, to), "unclog");
        if (active) self.wakeStreamWaiters();
    }

    fn unclogAll(self: *SharedRuntime) !void {
        try self.settleArrivals();
        const clogged_count = self.cloggedLinkCount();
        for (self.links) |*link| {
            link.clogged_until = 0;
            link.auto_clog_schedule = .pending;
        }
        try self.world.record("network.unclog_all clogged_count={}", .{clogged_count});
        for (0..self.links.len) |index| try self.unmirrorClog(index, "unclog_all");
        if (clogged_count > 0) self.wakeStreamWaiters();
    }

    fn heal(self: *SharedRuntime) !void {
        try self.settleArrivals();
        const disabled_count = self.disabledLinkCount();
        const down_count = self.downNodeCount();
        const clogged_count = self.cloggedLinkCount();
        for (self.links) |*link| {
            link.manual_enabled = true;
            link.auto_enabled = true;
            link.clogged_until = 0;
            link.link_fault = null;
            link.clog_fault = null;
        }
        const healed_faults = self.registry.clear();
        self.auto_partition_fault = null;
        @memset(self.down_nodes, false);
        self.auto_partitioned_node = null;
        self.auto_partition_changed_at_ns = self.world.now();
        self.clearAutoClogSchedules();
        self.auto_partition_schedule = .pending;
        try self.world.record(
            "network.heal disabled_count={} down_count={} clogged_count={}",
            .{ disabled_count, down_count, clogged_count },
        );
        try self.world.record("network.fault_heal_all faults={}", .{healed_faults});
        self.registryChanged();
        if (clogged_count > 0) self.wakeStreamWaiters();
    }

    fn healLinks(self: *SharedRuntime) !void {
        try self.settleArrivals();
        const disabled_count = self.disabledLinkCount();
        for (self.links) |*link| {
            link.manual_enabled = true;
            link.auto_enabled = true;
            link.link_fault = null;
        }
        self.auto_partitioned_node = null;
        self.auto_partition_changed_at_ns = self.world.now();
        self.auto_partition_schedule = .pending;
        self.auto_partition_fault = null;
        const healed = self.registry.removeWhere({}, struct {
            fn notHold(_: void, fault: *const faults_module.Active) bool {
                return fault.mode != .hold;
            }
        }.notHold);
        try self.world.record("network.heal_links disabled_count={}", .{disabled_count});
        try self.world.record("network.fault_heal_all faults={} scope=links", .{healed});
        self.registryChanged();
    }

    fn restoreCoreLiveness(self: *SharedRuntime, core: []const NodeId) !void {
        try self.validateNodes(core);
        try self.settleArrivals();
        const now_ns = self.world.now();
        var restored_links: usize = 0;
        var cleared_clogs: usize = 0;
        for (core) |from| {
            for (core) |to| {
                if (from == to) continue;
                const link = &self.links[try self.pathIndex(from, to)];
                if (!link.enabled()) restored_links += 1;
                if (link.clogged_until > now_ns) cleared_clogs += 1;
                link.manual_enabled = true;
                link.auto_enabled = true;
                link.clogged_until = 0;
                link.auto_clog_schedule = .pending;
                link.link_fault = null;
                link.clog_fault = null;
                _ = self.registry.clearPath(try self.pathIndex(from, to));
            }
        }
        if (self.auto_partition_fault) |id| {
            if (self.registry.find(id) == null) self.auto_partition_fault = null;
        }
        var revived_nodes: usize = 0;
        for (core) |node| {
            if (self.down_nodes[@intCast(node)]) revived_nodes += 1;
            self.down_nodes[@intCast(node)] = false;
        }
        try self.world.record(
            "network.liveness_restore core_count={} restored_links={} cleared_clogs={} revived_nodes={}",
            .{ core.len, restored_links, cleared_clogs, revived_nodes },
        );
        self.registryChanged();
        if (cleared_clogs > 0) self.wakeStreamWaiters();
    }

    fn expireDeterministicFaults(self: *SharedRuntime) !void {
        try self.settleArrivals();
        const now_ns = self.world.now();
        for (self.links, 0..) |*link, index| {
            if (link.clogged_until == 0 or link.clogged_until > now_ns) continue;
            const from: NodeId = @intCast(index / self.process_count);
            const to: NodeId = @intCast(index % self.process_count);
            link.clogged_until = 0;
            link.auto_clog_schedule = .pending;
            try self.world.record("network.unclog from={} to={} active=false", .{ from, to });
        }
        try self.expireRegistryFaults();
        self.tcp.pump();
    }

    fn evolveTickFaults(self: *SharedRuntime) !void {
        try self.ensureAutoSchedules();
        try self.expireDeterministicFaults();
        try self.ensureAutoClogSchedulesFrom(self.world.now());
        try self.fireDueAutoPartition();
        try self.fireDueAutoClogs();
        self.last_fault_evolution_ns = self.world.now();
    }

    fn evolveFor(self: *SharedRuntime, duration_ns: clock_module.Duration) !void {
        // Retained for VTable source compatibility. Composition code uses the
        // shared fault-evolution participant through SimControl.
        const tick_ns = self.world.clock().tick_ns;
        if (duration_ns % tick_ns != 0) return error.DurationNotTickAligned;
        if (duration_ns == 0) return;

        const end_ns = try addTimestamp(self.world.now(), duration_ns);
        try self.evolveTickFaults();
        while (true) {
            const boundary_ns = (try self.nextFaultBoundaryBeforeOrAt(end_ns)) orelse break;
            if (boundary_ns > self.world.now()) {
                try self.world.runFor(boundary_ns - self.world.now());
            }
            try self.evolveTickFaults();
        }

        if (end_ns > self.world.now()) {
            try self.world.runFor(end_ns - self.world.now());
            try self.evolveTickFaults();
        }
        try self.finishRunFor();
    }

    fn finishRunFor(self: *SharedRuntime) !void {
        try self.expireDeterministicFaults();
        self.last_fault_evolution_ns = self.world.now();
    }

    // Raw clock advances bypass fault evolution. Settle both transports in
    // the same order before choosing an idle deadline or recording sockets.
    fn pumpPackets(self: *SharedRuntime) void {
        if (self.udp) |*udp| udp.pump();
        self.tcp.pump();
    }

    /// Earliest network event the scheduler should advance time for.
    fn nextEssentialEventAt(self: *SharedRuntime) ?clock_module.Timestamp {
        const next = self.tcp.nextEssentialEventAt();
        if (self.udp) |*udp| {
            if (udp.nextEventAt()) |at| {
                if (at > self.world.now()) return minOptionalTimestamp(next, at);
            }
        }
        return next;
    }

    fn fireDueAutoClogs(self: *SharedRuntime) !void {
        const faults = self.faults;
        if (faults.path_clog_rate.numerator == 0) return;

        const now_ns = self.world.now();
        for (self.links, 0..) |*link, index| {
            const at_ns = switch (link.auto_clog_schedule) {
                .at => |value| value,
                .pending, .beyond_clock => continue,
            };
            if (at_ns > now_ns) continue;
            link.auto_clog_schedule = .pending;
            if (link.clogged_until > now_ns) continue;
            if (std.math.maxInt(clock_module.Timestamp) - now_ns < faults.path_clog_duration_ns) {
                link.auto_clog_schedule = .beyond_clock;
                continue;
            }

            const from: NodeId = @intCast(index / self.process_count);
            const to: NodeId = @intCast(index % self.process_count);
            link.clogged_until = now_ns + faults.path_clog_duration_ns;
            try self.world.record(
                "network.clog from={} to={} duration_ns={} until_ns={} automatic=true",
                .{ from, to, faults.path_clog_duration_ns, link.clogged_until },
            );
            try self.mirrorClog(index, .auto_clog);
        }
    }

    fn fireDueAutoPartition(self: *SharedRuntime) !void {
        const faults = self.faults;
        if (self.auto_partitioned_node) |node| {
            const at_ns = switch (self.auto_partition_schedule) {
                .at => |value| value,
                .pending, .beyond_clock => return,
            };
            if (at_ns > self.world.now()) return;
            self.clearAutoPartitionLinks();
            self.auto_partitioned_node = null;
            self.auto_partition_changed_at_ns = self.world.now();
            self.auto_partition_schedule = .pending;
            try self.world.record("network.auto_heal node={}", .{node});
            if (self.auto_partition_fault) |id| {
                self.auto_partition_fault = null;
                try self.removeFault(id, "auto_heal");
            }
            return;
        }

        if (faults.partition_rate.numerator == 0) return;
        const at_ns = switch (self.auto_partition_schedule) {
            .at => |value| value,
            .pending, .beyond_clock => return,
        };
        if (at_ns > self.world.now()) return;

        const isolated_index = try self.world.chooseIntLessThan(
            "network.auto_partition_node",
            usize,
            self.service_node_count,
        );
        const isolated: NodeId = @intCast(isolated_index);
        self.applyAutoPartition(isolated);
        self.auto_partitioned_node = isolated;
        self.auto_partition_changed_at_ns = self.world.now();
        self.auto_partition_schedule = .pending;
        try self.world.record(
            "network.auto_partition node={} isolated_count=1 connected_count={}",
            .{ isolated, self.process_count - 1 },
        );
        var paths = try self.registry.emptyPaths();
        var paths_owned = true;
        errdefer if (paths_owned) paths.deinit(self.world.allocator);
        for (0..self.process_count) |other_index| {
            if (other_index == isolated) continue;
            const other: NodeId = @intCast(other_index);
            paths.set(try self.pathIndex(isolated, other));
            paths.set(try self.pathIndex(other, isolated));
        }
        paths_owned = false;
        const fault = try self.commitFault(.auto_partition, .drop, paths, null, .{});
        self.auto_partition_fault = fault.id;
    }

    fn ensureAutoSchedules(self: *SharedRuntime) !void {
        const now_ns = self.world.now();
        const tick_ns = self.world.clock().tick_ns;
        const from_ns = if (now_ns >= self.last_fault_evolution_ns and now_ns - self.last_fault_evolution_ns == tick_ns)
            self.last_fault_evolution_ns
        else
            now_ns;
        try self.ensureAutoClogSchedulesFrom(from_ns);
        if (self.auto_partition_schedule == .pending) {
            try self.scheduleAutoPartitionFrom(from_ns);
        }
    }

    fn ensureAutoClogSchedulesFrom(self: *SharedRuntime, from_ns: clock_module.Timestamp) !void {
        for (self.links) |*link| {
            if (link.auto_clog_schedule == .pending) {
                try self.scheduleAutoClogFrom(link, from_ns);
            }
        }
    }

    fn clearAutoClogSchedules(self: *SharedRuntime) void {
        for (self.links) |*link| link.auto_clog_schedule = .pending;
    }

    fn scheduleAutoClogFrom(self: *SharedRuntime, link: *Link, from_ns: clock_module.Timestamp) !void {
        link.auto_clog_schedule = .pending;
        if (self.faults.path_clog_rate.numerator == 0) return;
        if (link.clogged_until != 0 and link.clogged_until >= from_ns) return;
        const ticks = (try self.sampleNextOccurrenceTicks(
            "network.auto_clog_schedule",
            self.faults.path_clog_rate,
        )) orelse {
            link.auto_clog_schedule = .beyond_clock;
            return;
        };
        const at_ns = addDurationTicks(from_ns, ticks, self.world.clock().tick_ns) catch {
            link.auto_clog_schedule = .beyond_clock;
            return;
        };
        link.auto_clog_schedule = .{ .at = at_ns };
    }

    fn scheduleAutoPartitionFrom(self: *SharedRuntime, from_ns: clock_module.Timestamp) !void {
        self.auto_partition_schedule = .pending;
        const rate = if (self.auto_partitioned_node == null)
            self.faults.partition_rate
        else
            self.faults.unpartition_rate;
        if (rate.numerator == 0) return;

        const stability_ns = if (self.auto_partitioned_node == null)
            self.faults.partition_stability_min_ns
        else
            self.faults.unpartition_stability_min_ns;
        const floor_ns = addTimestamp(self.auto_partition_changed_at_ns, stability_ns) catch {
            self.auto_partition_schedule = .beyond_clock;
            return;
        };
        const eligible_from = if (floor_ns <= from_ns) from_ns else floor_ns - self.world.clock().tick_ns;
        const ticks = (if (self.auto_partitioned_node == null)
            try self.sampleNextOccurrenceTicks("network.auto_partition_schedule", rate)
        else
            try self.sampleNextOccurrenceTicks("network.auto_heal_schedule", rate)) orelse {
            self.auto_partition_schedule = .beyond_clock;
            return;
        };
        const at_ns = addDurationTicks(eligible_from, ticks, self.world.clock().tick_ns) catch {
            self.auto_partition_schedule = .beyond_clock;
            return;
        };
        self.auto_partition_schedule = .{ .at = at_ns };
    }

    fn sampleNextOccurrenceTicks(
        self: *SharedRuntime,
        comptime site_id: []const u8,
        rate: env_module.BuggifyRate,
    ) !?u64 {
        std.debug.assert(rate.numerator > 0);
        std.debug.assert(rate.numerator <= rate.denominator);
        if (rate.numerator == rate.denominator) return 1;

        const random_space: u64 = 1 << 53;
        const draw = try self.world.chooseIntLessThan(
            site_id,
            u64,
            random_space,
        );
        // An omitted schedule must stay absent however far the harness runs.
        if (draw == 0) return null;
        const uniform = (@as(f64, @floatFromInt(draw)) + 1.0) / (@as(f64, @floatFromInt(random_space)) + 1.0);
        const failure_probability =
            @as(f64, @floatFromInt(rate.denominator - rate.numerator)) /
            @as(f64, @floatFromInt(rate.denominator));
        const ticks = @ceil(std.math.log(f64, failure_probability, uniform));
        return @max(@as(u64, 1), @as(u64, @intFromFloat(ticks)));
    }

    fn nextFaultBoundaryBeforeOrAt(self: *SharedRuntime, end_ns: clock_module.Timestamp) !?clock_module.Timestamp {
        try self.ensureAutoSchedules();
        return self.nextScheduledFaultBoundaryBeforeOrAt(end_ns);
    }

    fn nextScheduledFaultBoundaryBeforeOrAt(self: *const SharedRuntime, end_ns: clock_module.Timestamp) ?clock_module.Timestamp {
        var next: ?clock_module.Timestamp = null;
        for (self.links) |link| {
            if (link.clogged_until > self.world.now() and link.clogged_until <= end_ns) {
                next = minOptionalTimestamp(next, link.clogged_until);
            }
            const auto_clog_at_ns = switch (link.auto_clog_schedule) {
                .at => |value| value,
                .pending, .beyond_clock => continue,
            };
            if (auto_clog_at_ns > self.world.now() and auto_clog_at_ns <= end_ns) {
                next = minOptionalTimestamp(next, auto_clog_at_ns);
            }
        }
        if (self.registry.nextExpiryAfter(self.world.now(), end_ns)) |expiry| {
            next = minOptionalTimestamp(next, expiry);
        }
        if (self.udp) |*udp| {
            if (udp.nextEventAt()) |at| {
                if (at > self.world.now() and at <= end_ns) next = minOptionalTimestamp(next, at);
            }
        }
        if (self.tcp.nextEventBeforeOrAt(end_ns)) |event_at| next = minOptionalTimestamp(next, event_at);
        const auto_partition_at_ns = switch (self.auto_partition_schedule) {
            .at => |value| value,
            .pending, .beyond_clock => return next,
        };
        if (auto_partition_at_ns > self.world.now() and auto_partition_at_ns <= end_ns) {
            next = minOptionalTimestamp(next, auto_partition_at_ns);
        }
        return next;
    }

    fn clearAutoPartitionLinks(self: *SharedRuntime) void {
        for (self.links) |*link| link.auto_enabled = true;
    }

    fn applyAutoPartition(self: *SharedRuntime, isolated: NodeId) void {
        self.clearAutoPartitionLinks();
        for (0..self.process_count) |other_index| {
            if (other_index == isolated) continue;
            const other: NodeId = @intCast(other_index);
            self.links[self.pathIndex(isolated, other) catch unreachable].auto_enabled = false;
            self.links[self.pathIndex(other, isolated) catch unreachable].auto_enabled = false;
        }
    }

    fn disabledLinkCount(self: *const SharedRuntime) usize {
        var count: usize = 0;
        for (self.links) |link| {
            if (!link.enabled()) count += 1;
        }
        return count;
    }

    fn downNodeCount(self: *const SharedRuntime) usize {
        var count: usize = 0;
        for (self.down_nodes) |down| {
            if (down) count += 1;
        }
        return count;
    }

    fn cloggedLinkCount(self: *const SharedRuntime) usize {
        var count: usize = 0;
        const now_ns = self.world.now();
        for (self.links) |link| {
            if (link.clogged_until > now_ns) count += 1;
        }
        return count;
    }
};

fn validateTopology(nodes: usize, service_nodes: usize, path_capacity: usize) NetworkError!usize {
    if (nodes == 0 or nodes > @as(usize, std.math.maxInt(NodeId)) + 1) return error.InvalidNode;
    if (service_nodes > nodes) return error.InvalidNode;
    if (path_capacity == 0) return error.EventQueueFull;
    return if (service_nodes == 0) nodes else service_nodes;
}

fn deinitSharedRuntime(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const runtime: *SharedRuntime = @ptrCast(@alignCast(ptr));
    runtime.deinit(allocator);
    allocator.destroy(runtime);
}

fn sharedControl(ptr: *anyopaque) *SharedRuntime {
    return @ptrCast(@alignCast(ptr));
}

const shared_control_vtable: AnyNetworkControl.VTable = .{
    .set_lossiness = sharedControlSetLossiness,
    .set_latency = sharedControlSetLatency,
    .set_clogs = sharedControlSetClogs,
    .set_partition_dynamics = sharedControlSetPartitionDynamics,
    .set_node = sharedControlSetNode,
    .set_link = sharedControlSetLink,
    .clog = sharedControlClog,
    .unclog = sharedControlUnclog,
    .unclog_all = sharedControlUnclogAll,
    .partition = sharedControlPartition,
    .isolate = sharedControlIsolate,
    .cut = sharedControlCut,
    .degrade = sharedControlDegrade,
    .heal_fault = sharedControlHealFault,
    .active_faults = sharedControlActiveFaults,
    .add_host_name = sharedControlAddHostName,
    .record_netstat = sharedControlRecordNetstat,
    .next_essential_event_at = sharedControlNextEssentialEventAt,
    .semantics = sharedControlSemantics,
    .heal = sharedControlHeal,
    .heal_links = sharedControlHealLinks,
    .restore_core_liveness = sharedControlRestoreCoreLiveness,
    .evolve_tick_faults = sharedControlEvolveTickFaults,
    .evolve_for = sharedControlEvolveFor,
    .next_fault_boundary_before_or_at = sharedControlNextFaultBoundaryBeforeOrAt,
    .finish_run_for = sharedControlFinishRunFor,
    .world = sharedControlWorld,
    .shared = sharedControlShared,
};

fn sharedControlSetLossiness(ptr: *anyopaque, options: NetworkLossOptions) ControlError!void {
    try sharedControl(ptr).setLossiness(options);
}

fn sharedControlSetLatency(ptr: *anyopaque, options: NetworkLatencyOptions) ControlError!void {
    try sharedControl(ptr).setLatency(options);
}

fn sharedControlSetClogs(ptr: *anyopaque, options: NetworkClogOptions) ControlError!void {
    try sharedControl(ptr).setClogs(options);
}

fn sharedControlSetPartitionDynamics(ptr: *anyopaque, options: NetworkPartitionDynamicsOptions) ControlError!void {
    try sharedControl(ptr).setPartitionDynamics(options);
}

fn sharedControlSetNode(ptr: *anyopaque, node: NodeId, up: bool) ControlError!void {
    try sharedControl(ptr).setNode(node, up);
}

fn sharedControlSetLink(ptr: *anyopaque, from: NodeId, to: NodeId, enabled: bool) ControlError!void {
    try sharedControl(ptr).setLink(from, to, enabled);
}

fn sharedControlClog(ptr: *anyopaque, from: NodeId, to: NodeId, duration_ns: clock_module.Duration) ControlError!void {
    try sharedControl(ptr).clog(from, to, duration_ns);
}

fn sharedControlUnclog(ptr: *anyopaque, from: NodeId, to: NodeId) ControlError!void {
    try sharedControl(ptr).unclog(from, to);
}

fn sharedControlUnclogAll(ptr: *anyopaque) ControlError!void {
    try sharedControl(ptr).unclogAll();
}

fn sharedControlPartition(ptr: *anyopaque, left: []const NodeId, right: []const NodeId, options: FaultOptions) ControlError!Fault {
    return sharedControl(ptr).partitionGroups(left, right, options);
}

fn sharedControlIsolate(ptr: *anyopaque, node: NodeId, options: FaultOptions) ControlError!Fault {
    return sharedControl(ptr).isolate(node, options);
}

fn sharedControlCut(ptr: *anyopaque, from: NodeId, to: NodeId, options: FaultOptions) ControlError!Fault {
    return sharedControl(ptr).cut(from, to, options);
}

fn sharedControlDegrade(ptr: *anyopaque, from: NodeId, to: NodeId, options: DegradeOptions) ControlError!Fault {
    return sharedControl(ptr).degrade(from, to, options);
}

fn sharedControlHealFault(ptr: *anyopaque, fault: Fault) ControlError!void {
    try sharedControl(ptr).healFault(fault);
}

fn sharedControlActiveFaults(ptr: *anyopaque) usize {
    return sharedControl(ptr).registry.faults.items.len;
}

fn sharedControlAddHostName(ptr: *anyopaque, name: []const u8, node: NodeId) ControlError!void {
    const shared = sharedControl(ptr);
    try shared.validateNode(node);
    try shared.fabric.registerName(name, node);
    try shared.world.record("network.host_name name={s} node={}", .{ name, node });
}

pub fn settleDuePackets(control: AnyNetworkControl) void {
    if (sharedFromControl(control)) |shared| shared.pumpPackets();
}

fn sharedControlRecordNetstat(ptr: *anyopaque, reason: []const u8) ControlError!void {
    const shared = sharedControl(ptr);
    shared.pumpPackets();
    try shared.tcp.beginNetstat(reason);
    if (shared.udp) |*udp| try udp.recordNetstat();
    try shared.world.record("netstat.end reason={s}", .{reason});
}

fn sharedControlNextEssentialEventAt(ptr: *anyopaque) ?clock_module.Timestamp {
    return sharedControl(ptr).nextEssentialEventAt();
}

fn sharedControlSemantics(ptr: *anyopaque) ?types.Semantics {
    return sharedControl(ptr).semantics;
}

fn sharedControlHeal(ptr: *anyopaque) ControlError!void {
    try sharedControl(ptr).heal();
}

fn sharedControlHealLinks(ptr: *anyopaque) ControlError!void {
    try sharedControl(ptr).healLinks();
}

fn sharedControlRestoreCoreLiveness(ptr: *anyopaque, core: []const NodeId) ControlError!void {
    try sharedControl(ptr).restoreCoreLiveness(core);
}

fn sharedControlEvolveTickFaults(ptr: *anyopaque) ControlError!void {
    try sharedControl(ptr).evolveTickFaults();
}

fn sharedControlEvolveFor(ptr: *anyopaque, duration_ns: clock_module.Duration) ControlError!void {
    try sharedControl(ptr).evolveFor(duration_ns);
}

fn sharedControlNextFaultBoundaryBeforeOrAt(ptr: *anyopaque, end_ns: clock_module.Timestamp) ControlError!?clock_module.Timestamp {
    return try sharedControl(ptr).nextFaultBoundaryBeforeOrAt(end_ns);
}

fn sharedControlFinishRunFor(ptr: *anyopaque) ControlError!void {
    try sharedControl(ptr).finishRunFor();
}

fn sharedControlWorld(ptr: *anyopaque) ?*World {
    return sharedControl(ptr).world;
}

fn sharedControlShared(ptr: *anyopaque) ?*anyopaque {
    return sharedControl(ptr);
}

pub fn initSimControl(world: *World, options: SimNetworkOptions) !AnyNetworkControl {
    const shared = try SharedRuntime.init(world, options);
    return shared.control();
}

fn sharedFromControl(control: AnyNetworkControl) ?*SharedRuntime {
    const ptr = control.vtable.shared(control.ptr) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn addTimestamp(
    timestamp: clock_module.Timestamp,
    duration_ns: clock_module.Duration,
) NetworkError!clock_module.Timestamp {
    return std.math.add(clock_module.Timestamp, timestamp, duration_ns) catch error.ClockOverflow;
}

fn addDurationTicks(
    timestamp: clock_module.Timestamp,
    ticks: u64,
    tick_ns: clock_module.Duration,
) NetworkError!clock_module.Timestamp {
    const duration_ns = std.math.mul(clock_module.Duration, ticks, tick_ns) catch return error.ClockOverflow;
    return addTimestamp(timestamp, duration_ns);
}

fn minOptionalTimestamp(
    current: ?clock_module.Timestamp,
    candidate: clock_module.Timestamp,
) ?clock_module.Timestamp {
    return if (current) |value| @min(value, candidate) else candidate;
}

pub fn endpointFromControl(comptime Payload: type, control: AnyNetworkControl, node: NodeId) !Endpoint(Payload) {
    const shared = sharedFromControl(control) orelse return error.NetworkUnavailable;
    try shared.validateNode(node);
    return try TypedRuntime(Payload).endpoint(shared, node);
}

pub fn resolveName(control: AnyNetworkControl, name: []const u8) ?NodeId {
    const shared = sharedFromControl(control) orelse return null;
    return shared.fabric.resolveName(name);
}

pub fn attachSocketNotifierFromControl(control: AnyNetworkControl, notifier: Fabric.Notifier) void {
    const shared = sharedFromControl(control) orelse return;
    shared.fabric.notifier = notifier;
}

pub fn udpEngineFromControl(control: AnyNetworkControl) ?*udp_module.Engine {
    const shared = sharedFromControl(control) orelse return null;
    return if (shared.udp) |*udp| udp else null;
}

pub fn tcpEngineFromControl(control: AnyNetworkControl) ?*tcp_module.Engine {
    const shared = sharedFromControl(control) orelse return null;
    return shared.tcp;
}

pub fn processCountFromControl(control: AnyNetworkControl) ?usize {
    const shared = sharedFromControl(control) orelse return null;
    return shared.process_count;
}

pub fn attachStreamWaitObserverFromControl(
    control: AnyNetworkControl,
    observer: StreamWaitObserver,
) void {
    const shared = sharedFromControl(control) orelse return;
    shared.stream_wait_observer = observer;
}

fn sampleLatency(shared: *SharedRuntime) !clock_module.Duration {
    const faults = shared.faults;
    const tick_ns = shared.world.clock().tick_ns;
    if (faults.latency_jitter_ns == 0) return faults.min_latency_ns;

    const max_jitter_ticks = faults.latency_jitter_ns / tick_ns;
    const jitter_ticks = if (max_jitter_ticks == std.math.maxInt(clock_module.Duration))
        try shared.world.chooseU64("network.stream_latency")
    else
        try shared.world.chooseIntLessThan(
            "network.stream_latency",
            clock_module.Duration,
            max_jitter_ticks + 1,
        );
    const jitter_ns = std.math.mul(clock_module.Duration, jitter_ticks, tick_ns) catch unreachable;
    return std.math.add(clock_module.Duration, faults.min_latency_ns, jitter_ns) catch unreachable;
}

fn TypedRuntime(comptime Payload: type) type {
    const Handle = Endpoint(Payload);
    const Envelope = Handle.Envelope;

    const Packet = struct {
        id: u64,
        from: NodeId,
        to: NodeId,
        /// Nominal delivery time while in flight, advanced by elapsed
        /// holds. Once arrived, this is the immutable effective time.
        deliver_at: clock_module.Timestamp,
        /// Zero while in flight. At equal timestamps an arrival already
        /// observable before a manual change precedes one it releases.
        arrival_batch: u64 = 0,
        payload: Payload,
    };

    return struct {
        const Self = @This();

        shared: *SharedRuntime,
        queues: []std.ArrayList(Packet),
        next_packet_id: u64 = 0,
        arrival_batch: u64 = 0,

        fn endpoint(shared: *SharedRuntime, node: NodeId) !Handle {
            const runtime = try getOrInit(shared);
            return runtime.handle(node);
        }

        fn getOrInit(shared: *SharedRuntime) !*Self {
            if (shared.typedRuntime(Payload)) |existing| return existing;

            const allocator = shared.world.allocator;
            const runtime = try allocator.create(Self);
            errdefer allocator.destroy(runtime);

            const path_count = shared.process_count * shared.process_count;
            const queues = try allocator.alloc(std.ArrayList(Packet), path_count);
            errdefer allocator.free(queues);
            @memset(queues, .empty);

            runtime.* = .{
                .shared = shared,
                .queues = queues,
            };

            try shared.registerTypedRuntime(Payload, runtime);
            errdefer shared.unregisterTypedRuntime(Payload);

            try shared.world.registerTeardown(runtime, deinit);
            return runtime;
        }

        fn handle(self: *Self, node: NodeId) Handle {
            return .{ .ptr = self, .self_node = node, .vtable = &vtable };
        }

        fn send(self: *Self, from: NodeId, to: NodeId, payload: Payload) !void {
            const shared = self.shared;
            try shared.validateNode(from);
            try shared.validateNode(to);
            try validateRate(shared.faults.drop_rate);
            try shared.validateFaultLatency(shared.faults);

            const packet_id = self.next_packet_id;
            self.next_packet_id += 1;

            if (shared.down_nodes[@intCast(from)]) {
                try shared.world.record("network.drop id={} from={} to={} reason=source_down", .{ packet_id, from, to });
                return;
            }

            const drop_roll: u32 = if (shared.faults.drop_rate.numerator == 0) 0 else try shared.world.chooseIntLessThan(
                "network.typed_drop",
                u32,
                shared.faults.drop_rate.denominator,
            );
            if (shared.faults.drop_rate.fires(drop_roll)) {
                try shared.world.record(
                    "network.drop id={} from={} to={} drop_rate={}/{} roll={} reason=send_drop",
                    .{ packet_id, from, to, shared.faults.drop_rate.numerator, shared.faults.drop_rate.denominator, drop_roll },
                );
                return;
            }

            var latency_ns = try self.latency();
            const path = try shared.pathIndex(from, to);
            for (shared.registry.faults.items) |*fault| {
                if (fault.mode != .slow or !fault.covers(path)) continue;
                if (fault.until_ns) |until| if (until <= shared.world.now()) continue;
                latency_ns = std.math.add(clock_module.Duration, latency_ns, fault.delay_ns) catch return error.InvalidDuration;
                if (fault.jitter_ns > 0) {
                    const tick = shared.world.clock().tick_ns;
                    const max_ticks = fault.jitter_ns / tick;
                    const ticks = if (max_ticks == std.math.maxInt(u64))
                        try shared.world.chooseU64("network.typed_degrade_latency")
                    else
                        try shared.world.chooseIntLessThan("network.typed_degrade_latency", u64, max_ticks + 1);
                    latency_ns = std.math.add(clock_module.Duration, latency_ns, ticks * tick) catch return error.InvalidDuration;
                }
                if (fault.drop_rate.numerator > 0) {
                    const roll = try shared.world.chooseIntLessThan("network.typed_degrade_drop", u32, fault.drop_rate.denominator);
                    if (fault.drop_rate.fires(roll)) {
                        try shared.world.record("network.drop id={} from={} to={} reason=fault fault={} mode=slow roll={}", .{ packet_id, from, to, fault.id, roll });
                        return;
                    }
                }
            }
            if (std.math.maxInt(clock_module.Timestamp) - shared.world.now() < latency_ns) {
                return error.ClockOverflow;
            }

            const queue = &self.queues[path];
            // A lost packet frees its slot even if the receiver never polls.
            if (queue.items.len >= shared.path_capacity) try settle(self);
            var deliver_at = shared.world.now() + latency_ns;
            if (queue.items.len > 0) {
                deliver_at = @max(deliver_at, queue.items[queue.items.len - 1].deliver_at);
            }
            const packet: Packet = .{
                .id = packet_id,
                .from = from,
                .to = to,
                .deliver_at = deliver_at,
                .payload = payload,
            };

            if (queue.items.len >= shared.path_capacity) return error.EventQueueFull;
            try queue.ensureUnusedCapacity(shared.world.allocator, 1);

            try shared.world.record(
                "network.send id={} from={} to={} deliver_at={} latency_ns={}",
                .{ packet.id, packet.from, packet.to, packet.deliver_at, latency_ns },
            );

            // deliver_at was clamped to the tail above. Each path is FIFO.
            queue.appendAssumeCapacity(packet);
        }

        fn poll(self: *Self, node: NodeId) !?Envelope {
            try self.shared.validateNode(node);
            try self.shared.expireDeterministicFaults();
            const packet = (try self.popReadyFor(node)) orelse return null;
            return .{ .from = packet.from, .message = packet.payload };
        }

        fn awaitDelivery(self: *Self, node: NodeId) !?Envelope {
            try self.shared.validateNode(node);
            while (true) {
                try self.shared.expireDeterministicFaults();
                if (try self.popReadyFor(node)) |packet| {
                    return .{ .from = packet.from, .message = packet.payload };
                }
                const deliver_at = self.nextDeliveryAtFor(node) orelse return null;
                const now_ns = self.shared.world.now();
                // Only future arrivals remain after settling due packets.
                if (deliver_at <= now_ns) return null;
                try self.runForDeterministicFaults(deliver_at - now_ns);
            }
        }

        fn nextDeliveryAtFor(self: *const Self, node: NodeId) ?clock_module.Timestamp {
            var best: ?clock_module.Timestamp = null;
            for (self.queues, 0..) |queue, index| {
                const packet = if (queue.items.len == 0) continue else queue.items[0];
                if (packet.to != node) continue;
                const ready_at = self.packetReadyAt(index, packet) orelse continue;
                if (best == null or ready_at < best.?) best = ready_at;
            }
            return best;
        }

        /// Timed faults cover a half-open interval. A packet exactly on
        /// the expiry is outside the fault, even before the registry sweep.
        fn blockedAt(self: *const Self, path: usize, at: u64) bool {
            const link = self.shared.links[path];
            if (!link.manual_enabled or !link.auto_enabled) return true;
            if (!link.fault_blocked) return false;
            for (self.shared.registry.faults.items) |*fault| {
                if (fault.mode != .drop and fault.mode != .reject) continue;
                if (fault.until_ns) |until| if (until <= at) continue;
                if (fault.covers(path)) return true;
            }
            return false;
        }

        fn packetReadyAt(self: *const Self, path: usize, packet: Packet) ?clock_module.Timestamp {
            if (packet.arrival_batch != 0 or self.blockedAt(path, packet.deliver_at)) return packet.deliver_at;
            var at = @max(packet.deliver_at, self.shared.links[path].clogged_until);
            switch (self.shared.registry.holdUntil(path)) {
                .none => {},
                .until => |until| at = @max(at, until),
                .indefinite => return null,
            }
            return at;
        }

        fn settle(ptr: *anyopaque) ControlError!void {
            const self = fromOpaque(ptr);
            // Settle all paths as one batch, including when a sender needs
            // room. A manual heal can release more packets at this same
            // timestamp, after the receiver could already see this batch.
            self.arrival_batch += 1;
            for (self.queues, 0..) |queue, path| {
                if (queue.items.len != 0 and queue.items[queue.items.len - 1].arrival_batch == 0)
                    try self.settlePath(path);
            }
        }

        fn settlePath(self: *Self, path: usize) ControlError!void {
            const now = self.shared.world.now();
            const queue = &self.queues[path];
            var index: usize = 0;
            while (index < queue.items.len) {
                const packet = &queue.items[index];
                if (packet.deliver_at > now) break;
                if (packet.arrival_batch != 0) {
                    index += 1;
                    continue;
                }

                const ready = self.packetReadyAt(path, packet.*);
                if (ready == null or ready.? > now) {
                    // Charge only elapsed hold time. Manual healing may
                    // release this packet before a planned expiration.
                    packet.deliver_at = now;
                    index += 1;
                    continue;
                }
                if (self.shared.down_nodes[packet.to] or self.blockedAt(path, packet.deliver_at)) {
                    const reason: []const u8 = if (self.shared.down_nodes[packet.to]) "destination_down" else "link_disabled";
                    try self.shared.world.record("network.drop id={} from={} to={} reason={s}", .{ packet.id, packet.from, packet.to, reason });
                    _ = queue.orderedRemove(index);
                    continue;
                }
                packet.arrival_batch = self.arrival_batch;
                packet.deliver_at = ready.?;
                index += 1;
            }
        }

        fn popReadyFor(self: *Self, node: NodeId) !?Packet {
            const path = self.nextReadyLinkIndexFor(node) orelse return null;
            const packet = self.queues[path].items[0];
            try self.shared.world.record("network.deliver id={} from={} to={} now_ns={}", .{ packet.id, packet.from, packet.to, self.shared.world.now() });
            return self.queues[path].orderedRemove(0);
        }

        fn nextReadyLinkIndexFor(self: *const Self, node: NodeId) ?usize {
            var best_index: ?usize = null;
            var best_packet: Packet = undefined;
            for (self.queues, 0..) |queue, index| {
                if (queue.items.len == 0) continue;
                const packet = queue.items[0];
                if (packet.to != node) continue;
                if (packet.arrival_batch == 0) continue;
                if (best_index == null or packetLessThan(packet, best_packet)) {
                    best_index = index;
                    best_packet = packet;
                }
            }
            return best_index;
        }

        fn latency(self: *Self) !clock_module.Duration {
            return try sampleLatency(self.shared);
        }

        fn runForDeterministicFaults(self: *Self, duration_ns: clock_module.Duration) !void {
            const tick_ns = self.shared.world.clock().tick_ns;
            if (duration_ns % tick_ns != 0) return error.DurationNotTickAligned;
            var remaining = duration_ns;
            while (remaining > 0) : (remaining -= tick_ns) {
                try self.shared.world.tick();
                try self.shared.expireDeterministicFaults();
            }
        }

        fn packetLessThan(a: Packet, b: Packet) bool {
            if (a.deliver_at != b.deliver_at) return a.deliver_at < b.deliver_at;
            if (a.arrival_batch != b.arrival_batch) return a.arrival_batch < b.arrival_batch;
            return a.id < b.id;
        }

        fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            const runtime: *Self = @ptrCast(@alignCast(ptr));
            runtime.free(allocator);
        }

        fn free(runtime: *Self, allocator: std.mem.Allocator) void {
            for (runtime.queues) |*queue| queue.deinit(allocator);
            allocator.free(runtime.queues);
            allocator.destroy(runtime);
        }

        fn fromOpaque(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr));
        }

        fn vtableSend(ptr: *anyopaque, from: NodeId, to: NodeId, payload: Payload) ControlError!void {
            try fromOpaque(ptr).send(from, to, payload);
        }

        fn vtablePoll(ptr: *anyopaque, node: NodeId) anyerror!?Envelope {
            return try fromOpaque(ptr).poll(node);
        }

        fn vtableAwaitDelivery(ptr: *anyopaque, node: NodeId) anyerror!?Envelope {
            return try fromOpaque(ptr).awaitDelivery(node);
        }

        const vtable: Handle.VTable = .{
            .send = vtableSend,
            .poll = vtablePoll,
            .await_delivery = vtableAwaitDelivery,
        };
    };
}
