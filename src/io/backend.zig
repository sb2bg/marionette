//! Deterministic `std.Io` backend coordinator for simulation worlds.
//!
//! This module owns shared handle state and the `std.Io.VTable`. File, network,
//! futex, and error-translation behavior lives in focused sibling modules.
//! What each process owns, and how it is released when the process stops,
//! follows the ownership layer in `resources.zig`. Unsupported filesystem,
//! process, and concurrency operations fail closed.

const std = @import("std");
const descriptors = @import("descriptors.zig");
const descriptor = @import("handles.zig");
const file_locks = @import("file_locks.zig");
const FileLockRegistry = file_locks.FileLockRegistry;
const PathGate = file_locks.PathGate;
const batch = @import("batch.zig");
const futures = @import("futures.zig");
const clocks_module = @import("../clocks.zig");

const disk_module = @import("../disk/root.zig");
const FileStore = @import("file_store.zig");
const file_module = @import("file.zig");
const futex_module = @import("futex.zig");
const net_module = @import("net.zig");
const pipe_module = @import("pipe.zig");
const child_module = @import("child.zig");
const resources_module = @import("resources.zig");
const network_module = @import("../network/root.zig");
const World = @import("../world.zig").World;
const traceField = @import("../world.zig").traceField;

const Io = std.Io;
const SocketHandle = Io.net.Socket.Handle;
const ResourceOwner = resources_module.Owner;
const Stop = resources_module.Stop;
const Scope = resources_module.Scope;

pub const FutexWaitResult = futex_module.FutexWaitResult;
pub const FutexWaitSet = futex_module.FutexWaitSet;
pub const ProcessId = @import("task.zig").ProcessId;
pub const ProcessTaskControl = @import("task.zig").ProcessTaskControl;
pub const TaskRuntime = @import("task.zig").TaskRuntime;

pub const Backend = struct {
    pub fn fromUserdata(userdata: ?*anyopaque) *Backend {
        return @ptrCast(@alignCast(userdata.?));
    }

    pub fn supportsClock(clock: Io.Clock) bool {
        return switch (clock) {
            .real, .awake, .boot => true,
            .cpu_process, .cpu_thread => false,
        };
    }

    allocator: std.mem.Allocator,
    world: *World,
    disk: disk_module.Disk,
    sector_size: u64,
    network_control: network_module.AnyNetworkControl = network_module.AnyNetworkControl.unavailable(),
    process_registry: ?*ProcessRegistry = null,
    process_node: ?network_module.NodeId = null,
    process_alive: bool = true,
    /// Restarts of this node's process; evidence names the incarnation.
    incarnation: u64 = 0,
    /// Index of this host's storage domain in the process registry.
    storage_domain: usize = 0,
    /// The domain's id (its lowest host) when there are several domains,
    /// so evidence can name it; null for one shared domain.
    storage_domain_id: ?u16 = null,
    next_network_node: network_module.NodeId = 0,
    futex_wait_set: ?FutexWaitSet = null,
    task_runtime: ?TaskRuntime = null,
    /// Everything this process owns, a column per kind.
    resources: Resources = .{},
    next_group_id: usize = 1,
    next_futex_key: usize = 1,
    /// File metadata, locks, and path leases of a backend that no process
    /// registry places in a storage domain.
    local_domain: DomainStorage,
    next_handle: usize = 1000,
    next_ephemeral_port: u16 = ephemeral_port_min,
    next_batch_key: usize = 1,
    /// Bytes that child processes wrote to inherited stdout and stderr.
    inherited_output: std.ArrayList(u8) = .empty,
    next_pid: i32 = 100,
    programs: []const child_module.Program = &.{},

    /// The resources one process owns, a column per kind, each entry with its
    /// owner (`resources.Owner`). Stopping, reaping, leak inventory, and deinit walk these
    /// columns in fixed orders (see `resources.zig`); exit order is
    /// trace-visible.
    pub const Resources = struct {
        /// Sockets, files, and pipe ends, in the shared handle space.
        handles: std.ArrayList(descriptors.HandleEntry) = .empty,
        directory_handles: std.ArrayList(descriptors.DirectoryHandle) = .empty,
        /// Future result records live until their caller awaits or cancels
        /// them, so they outlive a stopped process.
        async_futures: std.ArrayList(*futures.AsyncFuture) = .empty,
        /// Task-only async contexts, retired when their task completes or is
        /// killed, independently of the future result record.
        async_closures: std.ArrayList(*futures.AsyncClosure) = .empty,
        group_closures: std.ArrayList(*futures.GroupClosure) = .empty,
        group_states: std.ArrayList(*futures.GroupState) = .empty,
        /// Logical keys of the futexes this process's tasks wait on.
        futex_keys: std.ArrayList(FutexKeyEntry) = .empty,
        /// Operation-scoped buffers (sector scratch, path copies) held across
        /// disk-latency suspension points. A task killed while parked never
        /// runs its defers, so the reaper frees them.
        op_scratch: std.ArrayList(OpScratch) = .empty,
        /// Tasks parked in a `Batch` await, keyed by the socket and pipe
        /// handles they watch, so a readiness wake on any of them reaches
        /// the batch.
        batch_waiters: std.ArrayList(BatchWaiter) = .empty,
        /// Waits on a child's future through `waitFutureDone`. An orphaned
        /// future is freed only once none remain.
        future_waits: std.ArrayList(futures.FutureWait) = .empty,
        children: std.ArrayList(*child_module.Child) = .empty,
        /// Children a node stop discarded, kept until their own task ends:
        /// the task that triggered the stop runs on until it suspends or
        /// returns, and its program still writes to its `Child`.
        discarded_children: std.ArrayList(*child_module.Child) = .empty,
        /// Tasks parked on a pipe end. An end is freed only once none remain.
        pipe_waits: std.ArrayList(PipeWait) = .empty,
        /// Pipe ends a node stop closed while a caller that survives the
        /// stop, such as the harness, still waited on them.
        detached_pipe_ends: std.ArrayList(DetachedPipeEnd) = .empty,
        /// Extra holders of a handle: children it was passed to as `.file`
        /// stdio or through `inherit_files` and `inherit_dirs`. A handle
        /// closes only once its last holder closes it.
        handle_holds: std.ArrayList(descriptors.HandleHold) = .empty,
    };

    /// Every column's kind, in the order each phase of `resources.zig` visits
    /// them. Exit and leak order are trace-visible. A column without a kind
    /// does not compile.
    const resource_kinds = .{
        descriptors.HandleKind,
        futures.FutureKind,
        futures.AsyncClosureKind,
        futures.GroupClosureKind,
        ChildKind,
        futures.GroupStateKind,
        descriptors.DirectoryKind,
        FutexKeyKind,
        ScratchKind,
        BatchWaitKind,
        futures.FutureWaitKind,
        DiscardedChildKind,
        PipeWaitKind,
        DetachedPipeEndKind,
        descriptors.HandleHoldKind,
    };
    const lifecycle = resources_module.Lifecycle(Backend, Resources, resource_kinds);

    const ChildKind = struct {
        pub const field = "children";
        pub const Entry = *child_module.Child;
        pub const scope: Scope = .process;

        /// Children die with their parent's tasks.
        pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
            child_ops.discardChildren(backend);
        }

        pub fn leaks(backend: *Backend, column: *std.ArrayList(Entry), node: usize) !bool {
            for (column.items) |child| {
                try backend.world.recordFields("resource.leak", &.{
                    traceField("node", .{ .uint = node }),
                    traceField("kind", .{ .text = "child" }),
                    traceField("handle", .{ .uint = @intCast(child.pid) }),
                    traceField("path", .{ .text = child.program.name }),
                });
            }
            return column.items.len != 0;
        }

        pub fn deinit_entry(backend: *Backend, child: Entry) void {
            child.deinit(backend.allocator);
        }
    };

    const FutexKeyKind = struct {
        pub const field = "futex_keys";
        pub const Entry = FutexKeyEntry;
        pub const scope: Scope = .process;

        /// Every waiter was a task of the stopped process.
        pub fn reap_stopped(_: *Backend, column: *std.ArrayList(Entry)) void {
            column.clearRetainingCapacity();
        }
    };

    const ScratchKind = struct {
        pub const field = "op_scratch";
        pub const Entry = OpScratch;
        pub const scope: Scope = .task;

        pub fn release(backend: *Backend, entry: Entry) void {
            backend.allocator.free(entry.buffer);
        }

        pub const deinit_entry = release;
    };

    const BatchWaitKind = struct {
        pub const field = "batch_waiters";
        pub const Entry = BatchWaiter;
        pub const scope: Scope = .task;

        pub fn release(_: *Backend, _: Entry) void {}
    };

    const DiscardedChildKind = struct {
        pub const field = "discarded_children";
        pub const Entry = *child_module.Child;
        pub const scope: Scope = .task;

        /// Its task ended: nothing reads the child or its future's result
        /// slot from that side any more.
        pub fn release(backend: *Backend, child: Entry) void {
            backend.orphanFuture(child.future.any_future.?);
            child.deinit(backend.allocator);
        }

        pub fn deinit_entry(backend: *Backend, child: Entry) void {
            child.deinit(backend.allocator);
        }
    };

    const PipeWaitKind = struct {
        pub const field = "pipe_waits";
        pub const Entry = PipeWait;
        pub const scope: Scope = .task;

        /// `reapEndedTasks` frees the ends left idle afterwards.
        pub fn release(_: *Backend, _: Entry) void {}
    };

    pub const PipeWait = struct {
        owner: ResourceOwner,
        end: *pipe_module.End,
    };

    const DetachedPipeEndKind = struct {
        pub const field = "detached_pipe_ends";
        pub const Entry = DetachedPipeEnd;
        pub const scope: Scope = .collector;

        pub fn deinit_entry(backend: *Backend, entry: Entry) void {
            pipe_ops.destroyEnd(backend.allocator, entry.end);
        }
    };

    pub const DetachedPipeEnd = struct {
        owner: ResourceOwner,
        end: *pipe_module.End,
    };

    pub const BatchWaiter = struct {
        owner: ResourceOwner,
        handle: u64,
        key: usize,
    };

    const OpScratch = struct {
        owner: ResourceOwner,
        buffer: []u8,
    };

    const FutexKeyEntry = struct {
        owner: ResourceOwner,
        address: usize,
        key: usize,
        waiters: usize = 0,
    };

    /// The storage domain this process's host belongs to.
    pub fn domainStorage(self: *Backend) *DomainStorage {
        return if (self.process_registry) |registry| &registry.domains[self.storage_domain] else &self.local_domain;
    }

    pub fn fileStore(self: *Backend) *FileStore {
        return &self.domainStorage().files;
    }

    /// Correlate a fault-induced disk error with the `std.Io` error the
    /// application receives, naming the node, incarnation, operation, modeled
    /// cause, and the fault event and decision that caused it. Errors that are
    /// not fault effects pass through unrecorded.
    ///
    /// Only fired faults raise these causes: `ReadError` and `WriteError`
    /// immediately after their fault roll, and `DiskCrashed` after a crash.
    /// `NoSpaceLeft` comes from the configured capacity, not a fault, so it
    /// is excluded rather than credited to whichever fault fired last.
    pub fn faultEffect(
        self: *Backend,
        comptime operation: []const u8,
        cause: disk_module.DiskError,
        mapped: anytype,
    ) @TypeOf(mapped) {
        switch (cause) {
            error.ReadError, error.WriteError, error.DiskCrashed => {},
            else => return mapped,
        }
        // A crashed disk names its own domain's crash, not whichever fault
        // fired last anywhere in the world.
        const domain_crash = if (cause == error.DiskCrashed) self.domainStorage().crash_fault else null;
        // An error with no fired fault behind it is not a fault effect.
        const fault = domain_crash orelse self.world.last_fault orelse return mapped;
        self.world.recordFields("io.fault_effect", &.{
            traceField("node", .{ .uint = self.process_node orelse 0 }),
            traceField("incarnation", .{ .uint = self.incarnation }),
            traceField("operation", .{ .literal = operation }),
            traceField("cause", .{ .literal = @errorName(cause) }),
            traceField("error", .{ .literal = @errorName(mapped) }),
            traceField("fault_event", .{ .uint = fault.event }),
            if (fault.decision) |decision| traceField("decision", .{ .uint = decision }) else traceField("decision", .{ .literal = "none" }),
        }) catch |err| self.world.latchRecordingFailure(err);
        return mapped;
    }

    /// Note an operation the simulator does not model before failing it.
    pub fn unmodeled(self: *Backend, comptime operation: []const u8) void {
        self.world.noteUnmodeled(operation, self.process_node orelse 0, self.incarnation);
    }

    pub fn init(allocator: std.mem.Allocator, world: *World, disk: disk_module.Disk, sector_size: u64) Backend {
        return .{
            .allocator = allocator,
            .world = world,
            .disk = disk,
            .sector_size = sector_size,
            .local_domain = .init(allocator),
        };
    }

    pub fn deinit(self: *Backend) void {
        // Handles close before the domain goes: closing a file releases its
        // lock in the domain.
        lifecycle.deinit(self, &self.resources, self.allocator);
        self.local_domain.deinit(self.allocator);
        self.inherited_output.deinit(self.allocator);
        self.* = undefined;
    }

    /// The owner of a resource the whole process shares.
    pub fn processOwner(self: *const Backend) ResourceOwner {
        return .{ .incarnation = self.incarnation };
    }

    /// The owner of a resource only the calling task can release.
    pub fn taskOwner(self: *Backend) ResourceOwner {
        return .{ .incarnation = self.incarnation, .task = self.currentTaskId() };
    }

    /// Allocate an operation-scoped buffer that survives task kill without
    /// leaking. Pair with `freeOpScratch` on the normal path.
    pub fn allocOpScratch(self: *Backend, len: usize) std.mem.Allocator.Error![]u8 {
        const buffer = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(buffer);
        try self.resources.op_scratch.append(self.allocator, .{
            .owner = self.taskOwner(),
            .buffer = buffer,
        });
        return buffer;
    }

    /// Register an externally allocated operation-scoped buffer for
    /// kill-safe cleanup. On failure the caller still owns the buffer.
    pub fn registerOpScratch(self: *Backend, buffer: []u8) std.mem.Allocator.Error!void {
        try self.resources.op_scratch.append(self.allocator, .{
            .owner = self.taskOwner(),
            .buffer = buffer,
        });
    }

    pub fn freeOpScratch(self: *Backend, buffer: []const u8) void {
        self.releaseOpScratch(buffer);
        self.allocator.free(buffer);
    }

    /// Unregister a buffer whose ownership moved elsewhere (for example into
    /// `FileMeta`) without freeing it.
    pub fn releaseOpScratch(self: *Backend, buffer: []const u8) void {
        for (self.resources.op_scratch.items, 0..) |candidate, index| {
            if (candidate.buffer.ptr == buffer.ptr) {
                _ = self.resources.op_scratch.swapRemove(index);
                return;
            }
        }
        unreachable; // released a buffer that was never registered
    }

    fn currentTaskId(self: *Backend) ?u64 {
        const runtime = self.task_runtime orelse return null;
        return runtime.currentTaskId();
    }

    pub fn io(self: *Backend) Io {
        return .{
            .userdata = self,
            .vtable = &sim_vtable,
        };
    }

    pub fn udpEngine(self: *const Backend) ?*network_module.internal.UdpEngine {
        return network_module.internal.udpEngineFromControl(self.network_control);
    }

    /// The TCP-lite engine when the network runs `tcp_v1`.
    pub fn tcpEngine(self: *const Backend) ?*network_module.internal.TcpEngine {
        return network_module.internal.tcpEngineFromControl(self.network_control);
    }

    pub fn processIsAlive(self: *const Backend) bool {
        return self.process_alive;
    }

    pub fn attachFutexWaitSet(self: *Backend, wait_set: FutexWaitSet) void {
        self.futex_wait_set = wait_set;
    }

    /// Attach a cooperative task runtime, enabling `Io.async` and
    /// `Io.concurrent` to spawn deterministic scheduler tasks.
    pub fn attachTaskRuntime(self: *Backend, runtime: TaskRuntime) void {
        self.task_runtime = runtime;
    }

    pub fn attachNetworkControl(self: *Backend, control: network_module.AnyNetworkControl) void {
        self.network_control = control;
    }

    pub fn attachProcessRegistry(self: *Backend, registry: *ProcessRegistry, node: network_module.NodeId) void {
        self.process_registry = registry;
        self.process_node = node;
    }

    fn findFutexKeyEntry(self: *Backend, address: usize) ?usize {
        for (self.resources.futex_keys.items, 0..) |entry, index| {
            if (entry.address == address) return index;
        }
        return null;
    }

    /// Keys are numbered across the world when a registry is attached, so
    /// the keys in traces do not depend on which process waits.
    fn allocateFutexKey(self: *Backend) usize {
        const next = if (self.process_registry) |registry| &registry.next_futex_key else &self.next_futex_key;
        const key = next.*;
        next.* += 1;
        return key;
    }

    pub fn beginFutexWait(self: *Backend, ptr: *const u32) usize {
        const address = @intFromPtr(ptr);
        // Sim futexes key by pointer identity within a process. If an
        // allocator later reuses the address for a different futex after all
        // old waiters are gone, a fresh logical key is also valid: no live
        // wait can observe the old key. Raw addresses never enter traces.
        const keys = &self.resources.futex_keys;
        if (self.findFutexKeyEntry(address)) |index| {
            keys.items[index].waiters += 1;
            return futex_module.waitKey(.futex, keys.items[index].key);
        }

        const key = self.allocateFutexKey();
        keys.append(self.allocator, .{
            .owner = self.processOwner(),
            .address = address,
            .key = key,
            .waiters = 1,
        }) catch @panic("failed to allocate sim futex key");
        return futex_module.waitKey(.futex, key);
    }

    pub fn endFutexWait(self: *Backend, ptr: *const u32) void {
        const keys = &self.resources.futex_keys;
        const index = self.findFutexKeyEntry(@intFromPtr(ptr)) orelse unreachable;
        std.debug.assert(keys.items[index].waiters > 0);
        keys.items[index].waiters -= 1;
        if (keys.items[index].waiters == 0) _ = keys.swapRemove(index);
    }

    pub fn futexWakeKey(self: *Backend, ptr: *const u32) ?usize {
        const index = self.findFutexKeyEntry(@intFromPtr(ptr)) orelse return null;
        return futex_module.waitKey(.futex, self.resources.futex_keys.items[index].key);
    }

    pub fn listenerWaitKey(_: *Backend, handle: SocketHandle) usize {
        return futex_module.waitKey(.listener, descriptor.id(handle));
    }

    pub fn connectionWaitKey(_: *Backend, handle: SocketHandle) usize {
        return futex_module.waitKey(.connection, descriptor.id(handle));
    }

    pub fn sleepWaitKey(_: *Backend) usize {
        return futex_module.waitKey(.sleep, 0);
    }

    /// Wake tasks blocked on a connection handle becoming ready, if a
    /// scheduler is attached. No-op in the bare-backend case.
    pub fn wakeBatchWaiters(self: *Backend, handle: u64) void {
        const wait_set = self.futex_wait_set orelse return;
        for (self.resources.batch_waiters.items) |waiter| {
            if (waiter.handle == handle) _ = wait_set.wake(waiter.key, std.math.maxInt(usize));
        }
    }

    pub fn wakeConnection(self: *Backend, handle: SocketHandle, count: usize) void {
        if (self.futex_wait_set) |wait_set| {
            _ = wait_set.wake(self.connectionWaitKey(handle), count);
        }
    }

    /// A harness fault change (clog, unclog, fault add or heal) wakes every
    /// reader on the node so it recomputes readiness.
    pub fn wakeConnectionsForNode(self: *Backend, node: network_module.NodeId) void {
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .connection => |connection_state| {
                if (connection_state.node == node) {
                    self.wakeConnection(entry.handle, std.math.maxInt(usize));
                }
            },
            .listener, .file, .pipe => {},
        };
    }

    /// Wake tasks blocked on a listener handle becoming ready, if a
    /// scheduler is attached. No-op in the bare-backend case.
    pub fn wakeListener(self: *Backend, handle: SocketHandle, count: usize) void {
        if (self.futex_wait_set) |wait_set| {
            _ = wait_set.wake(self.listenerWaitKey(handle), count);
        }
    }

    pub fn allocateNetworkNode(self: *Backend) error{NetworkDown}!?network_module.NodeId {
        if (!self.process_alive) return error.NetworkDown;
        const process_count = network_module.internal.processCountFromControl(self.network_control) orelse return null;
        if (self.process_node) |node| {
            if (@as(usize, node) >= process_count) return error.NetworkDown;
            return node;
        }

        if (@as(usize, self.next_network_node) >= process_count) return error.NetworkDown;
        const node = self.next_network_node;
        self.next_network_node += 1;
        return node;
    }

    pub const ListenerRef = descriptors.ListenerRef;
    pub const UnixBinding = descriptors.UnixBinding;
    pub const ListenerState = descriptors.ListenerState;
    pub const ConnectionState = descriptors.ConnectionState;
    pub const FileState = descriptors.FileState;
    pub const createHandle = descriptors.createHandle;
    pub const createHandleFor = descriptors.createHandleFor;
    pub const listener = descriptors.listener;
    pub const connection = descriptors.connection;
    pub const file = descriptors.file;
    pub const openDirectoryHandle = descriptors.openDirectoryHandle;
    pub const closeDirectoryHandle = descriptors.closeDirectoryHandle;
    pub const tagProgramHandle = descriptors.tagProgramHandle;
    pub const handleOpen = descriptors.handleOpen;
    pub const addHandleHold = descriptors.addHandleHold;
    pub const releaseHandleHold = descriptors.releaseHandleHold;
    pub const closeProgramHandles = descriptors.closeProgramHandles;
    pub const retireFileHandle = descriptors.retireFileHandle;
    pub const pipeEnd = descriptors.pipeEnd;
    pub const closeFileHandlesForIndex = descriptors.closeFileHandlesForIndex;
    pub const retireNetHandle = descriptors.retireNetHandle;
    pub const retireClosedNetHandleIfIdle = descriptors.retireClosedNetHandleIfIdle;
    pub const findEntry = descriptors.findEntry;

    /// The process ID of the simulated program whose task is calling, or
    /// null outside any program.
    pub fn callerPid(self: *Backend) ?i64 {
        return child_ops.callerPid(self);
    }

    pub const taskProgram = futures.taskProgram;
    pub const cancelProgramTasks = futures.cancelProgramTasks;
    pub const detachProgramMain = futures.detachProgramMain;
    pub const finishProgramTasks = futures.finishProgramTasks;
    pub const requestFutureCancel = futures.requestFutureCancel;
    pub const waitFutureDone = futures.waitFutureDone;
    pub const orphanFuture = futures.orphanFuture;

    pub fn allocateHandle(self: *Backend) SocketHandle {
        if (self.process_registry) |registry| return registry.allocateHandle();
        const handle = self.next_handle;
        self.next_handle += 1;
        return descriptor.fromId(handle);
    }

    pub fn allocateGroupId(self: *Backend) usize {
        if (self.process_registry) |registry| return registry.allocateGroupId();
        const id = self.next_group_id;
        self.next_group_id += 1;
        return id;
    }

    /// Sends `signal` to the children that `target` selects. Returns how
    /// many it selected.
    pub fn signalChildren(self: *Backend, target: child_module.SignalTarget, signal: child_module.Signal) usize {
        return child_ops.signal(self, target, signal);
    }

    /// Records that the calling task waits on `end`, and returns the wait
    /// for `endPipeWait`. Reserves room to detach every waited-on end, so a
    /// node stop never fails to keep one.
    pub fn beginPipeWait(self: *Backend, end: *pipe_module.End) std.mem.Allocator.Error!PipeWait {
        const wait: PipeWait = .{ .owner = self.taskOwner(), .end = end };
        try self.resources.pipe_waits.append(self.allocator, wait);
        errdefer _ = self.resources.pipe_waits.pop();
        try self.resources.detached_pipe_ends.ensureTotalCapacity(
            self.allocator,
            self.resources.detached_pipe_ends.items.len + self.resources.pipe_waits.items.len,
        );
        return wait;
    }

    /// Ends `wait`, and frees its end if it closed and this was the last
    /// wait on it. The wait keeps the owner it began with: a restart while
    /// a caller outside the node waits changes the node's incarnation.
    pub fn endPipeWait(self: *Backend, wait: PipeWait) void {
        const end = wait.end;
        for (self.resources.pipe_waits.items, 0..) |candidate, index| {
            if (std.meta.eql(candidate, wait)) {
                _ = self.resources.pipe_waits.swapRemove(index);
                break;
            }
        }
        self.releaseIdlePipeEnd(end);
    }

    pub fn hasPipeWait(self: *const Backend, end: *const pipe_module.End) bool {
        for (self.resources.pipe_waits.items) |wait| {
            if (wait.end == end) return true;
        }
        return false;
    }

    /// Frees `end` once it is closed and nothing waits on it, from the
    /// handle table or from the ends a node stop detached.
    fn releaseIdlePipeEnd(self: *Backend, end: *pipe_module.End) void {
        if (!end.closed or self.hasPipeWait(end)) return;
        for (self.resources.handles.items, 0..) |entry, index| switch (entry.state) {
            .pipe => |candidate| if (candidate == end) return descriptors.retireHandleAt(self, index),
            .listener, .connection, .file => {},
        };
        for (self.resources.detached_pipe_ends.items, 0..) |entry, index| {
            if (entry.end != end) continue;
            _ = self.resources.detached_pipe_ends.swapRemove(index);
            pipe_ops.destroyEnd(self.allocator, end);
            return;
        }
    }

    /// Frees the closed pipe ends whose last waits belonged to killed tasks.
    fn reclaimIdlePipeEnds(self: *Backend) void {
        var index: usize = 0;
        while (index < self.resources.handles.items.len) {
            switch (self.resources.handles.items[index].state) {
                .pipe => |end| if (end.closed and !self.hasPipeWait(end)) {
                    descriptors.retireHandleAt(self, index);
                    continue;
                },
                .listener, .connection, .file => {},
            }
            index += 1;
        }
        index = 0;
        while (index < self.resources.detached_pipe_ends.items.len) {
            const end = self.resources.detached_pipe_ends.items[index].end;
            if (self.hasPipeWait(end)) {
                index += 1;
                continue;
            }
            _ = self.resources.detached_pipe_ends.swapRemove(index);
            pipe_ops.destroyEnd(self.allocator, end);
        }
    }

    fn isUnspecifiedAddress(address: *const Io.net.IpAddress) bool {
        return switch (address.*) {
            .ip4 => |ip4| @as(u32, @bitCast(ip4.bytes)) == 0,
            .ip6 => |ip6| unspecified: {
                for (ip6.bytes) |byte| {
                    if (byte != 0) break :unspecified false;
                }
                break :unspecified true;
            },
        };
    }

    fn sameAddressFamilyAndPort(
        a: *const Io.net.IpAddress,
        b: *const Io.net.IpAddress,
    ) bool {
        if (a.getPort() != b.getPort()) return false;
        return switch (a.*) {
            .ip4 => switch (b.*) {
                .ip4 => true,
                .ip6 => false,
            },
            .ip6 => switch (b.*) {
                .ip4 => false,
                .ip6 => true,
            },
        };
    }

    fn listenerMatchesConnect(
        listener_address: *const Io.net.IpAddress,
        connect_address: *const Io.net.IpAddress,
    ) bool {
        if (!sameAddressFamilyAndPort(listener_address, connect_address)) return false;
        return isUnspecifiedAddress(listener_address) or listener_address.eql(connect_address);
    }

    fn listenerAddressesConflict(
        existing: *const Io.net.IpAddress,
        candidate: *const Io.net.IpAddress,
    ) bool {
        if (!sameAddressFamilyAndPort(existing, candidate)) return false;
        return isUnspecifiedAddress(existing) or
            isUnspecifiedAddress(candidate) or
            existing.eql(candidate);
    }

    pub fn findOpenListener(self: *Backend, address: *const Io.net.IpAddress) ?*descriptors.HandleEntry {
        for (self.resources.handles.items) |*entry| switch (entry.state) {
            .listener => |listener_state| {
                if (!listener_state.closed and
                    listenerMatchesConnect(&listener_state.address, address)) return entry;
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    /// The open Unix listener on this host bound at `binding`.
    pub fn findUnixListener(self: *Backend, binding: UnixBinding) ?ListenerRef {
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .listener => |listener_state| {
                const bound = listener_state.unix orelse continue;
                if (!listener_state.closed and bound.matches(binding)) return .{
                    .backend = self,
                    .handle = entry.handle,
                    .state = listener_state,
                };
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    pub fn findOpenListenerRef(self: *Backend, address: *const Io.net.IpAddress) ?ListenerRef {
        if (self.process_registry) |registry| return registry.findOpenListener(address);
        const entry = self.findOpenListener(address) orelse return null;
        return .{
            .backend = self,
            .handle = entry.handle,
            .state = entry.state.listener,
        };
    }

    pub fn findConflictingListenerRef(self: *Backend, address: *const Io.net.IpAddress) ?ListenerRef {
        if (self.process_registry) |registry| return registry.findConflictingListener(address);
        for (self.resources.handles.items) |entry| switch (entry.state) {
            .listener => |listener_state| {
                if (!listener_state.closed and
                    listenerAddressesConflict(&listener_state.address, address)) return .{
                    .backend = self,
                    .handle = entry.handle,
                    .state = listener_state,
                };
            },
            .connection, .file, .pipe => {},
        };
        return null;
    }

    pub const ephemeral_port_min: u16 = 49152;
    pub const ephemeral_port_max: u16 = 65535;

    /// Allocate a free port from the IANA dynamic range for a bind to port 0.
    /// The cursor rotates rather than reusing the lowest free port, and is
    /// shared across process backends so concurrent binds in a multi-process
    /// world cannot converge on the same candidate.
    pub fn allocateEphemeralPort(self: *Backend, address: *const Io.net.IpAddress) error{AddressInUse}!u16 {
        const range_len = @as(u17, ephemeral_port_max - ephemeral_port_min) + 1;
        var candidate = address.*;
        var attempts: u17 = 0;
        while (attempts < range_len) : (attempts += 1) {
            const port = self.takeEphemeralPortCursor();
            candidate.setPort(port);
            if (self.findConflictingListenerRef(&candidate) == null) return port;
        }
        return error.AddressInUse;
    }

    fn takeEphemeralPortCursor(self: *Backend) u16 {
        const cursor = if (self.process_registry) |registry|
            &registry.next_ephemeral_port
        else
            &self.next_ephemeral_port;
        const port = cursor.*;
        cursor.* = if (port == ephemeral_port_max) ephemeral_port_min else port + 1;
        return port;
    }

    pub fn registerListener(self: *Backend, handle: SocketHandle, address: Io.net.IpAddress) std.mem.Allocator.Error!void {
        if (self.process_registry) |registry| {
            try registry.registerListener(self, handle, address);
        }
    }

    pub fn unregisterListener(self: *Backend, handle: SocketHandle) void {
        if (self.process_registry) |registry| registry.unregisterListener(self, handle);
    }

    pub fn fileMeta(self: *Backend, file_state: *const FileState) *FileStore.FileMeta {
        const meta = self.fileStore().files.items[file_state.target.file];
        meta.refresh(self.disk);
        return meta;
    }

    pub fn fileDirectoryPath(file_state: *const FileState) ?[]const u8 {
        return switch (file_state.target) {
            .file => null,
            .directory => |directory| directory.path,
        };
    }

    /// The logical path a directory handle names. The cwd handle names the
    /// calling child program's working directory, or the root.
    pub fn directoryPath(self: *Backend, dir: Io.Dir) ?[]const u8 {
        if (dir.handle == Io.Dir.cwd().handle) return child_ops.callerCwd(self);
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.path;
        }
        return null;
    }

    /// The directory a handle opened, or null for the cwd handle.
    pub fn directoryHandleInode(self: *Backend, dir: Io.Dir) ?u64 {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.inode;
        }
        return null;
    }

    /// Whether the directory a handle opened has been removed, so its path
    /// is gone or names a replacement. As on a host, such a handle reaches
    /// nothing by name, and changes to the directory itself affect nothing.
    pub fn directoryHandleRemoved(self: *Backend, dir: Io.Dir) bool {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return self.directoryRemoved(handle.path, handle.inode);
        }
        return false;
    }

    pub fn fileDirectoryRemoved(self: *Backend, file_state: *const FileState) bool {
        return switch (file_state.target) {
            .file => false,
            .directory => |directory| self.directoryRemoved(directory.path, directory.inode),
        };
    }

    fn directoryRemoved(self: *Backend, path: []const u8, inode: u64) bool {
        if (std.mem.eql(u8, path, ".")) return false;
        const inspect = self.disk.vtable.inspect orelse return false;
        const snapshot = inspect(self.disk.ptr, inode) orelse return true;
        return !std.mem.eql(u8, snapshot.path, path);
    }

    pub fn resolvePathAlloc(
        self: *Backend,
        dir: Io.Dir,
        sub_path: []const u8,
        kind: disk_module.LogicalPathKind,
    ) (std.mem.Allocator.Error || error{ InvalidPath, InvalidDirHandle, DirectoryRemoved })![]u8 {
        const absolute = sub_path.len > 0 and sub_path[0] == '/';
        var first_relative: usize = 0;
        if (absolute) {
            while (first_relative < sub_path.len and sub_path[first_relative] == '/') {
                first_relative += 1;
            }
        }
        const relative = sub_path[first_relative..];

        if (relative.len == 0) {
            if (kind != .directory) return error.InvalidPath;
            return try self.allocator.dupe(u8, ".");
        }

        const base = if (absolute) "." else self.directoryPath(dir) orelse return error.InvalidDirHandle;
        if (!absolute and self.directoryHandleRemoved(dir)) return error.DirectoryRemoved;
        if (kind == .directory and std.mem.eql(u8, relative, ".")) {
            return try self.allocator.dupe(u8, base);
        }

        const resolved = if (std.mem.eql(u8, base, "."))
            try self.allocator.dupe(u8, relative)
        else
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, relative });
        errdefer self.allocator.free(resolved);
        disk_module.validateLogicalPath(resolved, kind) catch return error.InvalidPath;
        return resolved;
    }

    pub fn directoryExists(self: *Backend, path: []const u8) disk_module.DiskError!bool {
        return try self.statDirectory(path) != null;
    }

    pub fn statDirectory(self: *Backend, path: []const u8) disk_module.DiskError!?disk_module.Disk.StatDirResult {
        return self.disk.statDir(.{ .path = path }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    }

    pub fn createDirectory(self: *Backend, path: []const u8) disk_module.DiskError!void {
        try self.disk.createDir(.{ .path = path });
    }

    /// Create `path` and any missing parents. A non-null `mode` applies to
    /// every directory this call creates, as each host `mkdirat` would.
    pub fn createDirectoryPath(self: *Backend, path: []const u8, mode: ?u32) disk_module.DiskError!Io.Dir.CreatePathStatus {
        if (try self.directoryExists(path)) return .existed;

        var created = false;
        var components = std.mem.splitScalar(u8, path, '/');
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(self.allocator);
        while (components.next()) |component| {
            if (prefix.items.len != 0) try prefix.append(self.allocator, '/');
            try prefix.appendSlice(self.allocator, component);
            if (try self.directoryExists(prefix.items)) continue;
            self.createDirectory(prefix.items) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    if (try self.directoryExists(prefix.items)) continue;
                    return error.PathAlreadyExists;
                },
                else => return err,
            };
            if (mode) |requested| try self.disk.setMode(.{ .path = prefix.items, .mode = requested });
            created = true;
        }
        return if (created) .created else .existed;
    }

    pub fn directoryHandleCanIterate(self: *const Backend, dir: Io.Dir) bool {
        for (self.resources.directory_handles.items) |handle| {
            if (handle.handle == dir.handle) return handle.iterate;
        }
        return false;
    }

    pub fn discardFileIdentity(self: *Backend, index: usize) void {
        if (self.process_registry) |registry| {
            // File indices name entries of one domain's file store; another
            // domain's same index is an unrelated file.
            for (registry.backends) |*backend| {
                if (backend.domainStorage() == self.domainStorage()) backend.closeFileHandlesForIndex(index);
            }
        } else self.closeFileHandlesForIndex(index);
        self.fileStore().discard(index);
    }

    pub fn nowTimestamp(self: *const Backend) Io.Timestamp {
        return Io.Timestamp.fromNanoseconds(self.world.storageTimestamp(self.storage_domain_id));
    }

    /// The host whose clocks this process reads.
    pub fn clockHost(self: *const Backend) usize {
        return self.process_node orelse 0;
    }

    /// Project only after computing the target on the host's own clock.
    pub fn armDeadline(self: *Backend, deadline: *clocks_module.Deadline, timeout: Io.Timeout) void {
        self.world.armDeadline(deadline, self.currentTaskId(), self.clockHost(), timeout);
    }

    pub fn disarmDeadline(self: *Backend, deadline: *clocks_module.Deadline) void {
        self.world.disarmDeadline(deadline);
    }

    /// Phase 1 of `resources.zig`: stop this process. The host's TCP engine
    /// stops first, then each kind exits in `resource_kinds` order.
    pub fn exit(self: *Backend, how: Stop) void {
        self.process_alive = false;
        if (self.tcpEngine()) |engine| {
            // A process exit lets the kernel close its sockets (FIN, or RST
            // over unread data); a disk crash is a machine crash, and its
            // sockets vanish without a packet.
            const node = self.process_node orelse 0;
            switch (how) {
                .exit => engine.processExit(node),
                .crash => engine.machineCrash(node),
            }
        }
        lifecycle.exit(self, &self.resources, how);
    }

    /// A machine crash of a backend outside a process runtime: its storage
    /// goes stale and its process stops.
    pub fn onDiskCrash(self: *Backend) void {
        // The disk recorded its crash as the world's last fault just before.
        self.domainStorage().crash(self.world.last_fault);
        self.exit(.crash);
    }

    /// Phase 3, once the scheduler has destroyed the stopped process's tasks.
    /// Retiring its lock waits and path leases can hand them to other
    /// processes' tasks, so this runs per stopped process, in order.
    fn reapStopped(self: *Backend, task_control: ?ProcessTaskControl) void {
        self.fileLockRegistry().retireWaiters(self);
        self.pathGate().retireInactive(self, task_control, self.task_runtime);
        lifecycle.reapStopped(self, &self.resources);
    }

    /// Phase 3 for every backend. Memory only. Without task control no
    /// scheduler runs tasks, so none can have ended holding anything.
    fn reapEndedTasks(self: *Backend, task_control: ?ProcessTaskControl) void {
        const control = task_control orelse return;
        lifecycle.reapEndedTasks(self, &self.resources, control);
        // Killed waiters are gone now, so a discarded child's future, and a
        // pipe end they waited on, may be.
        futures.reclaimOrphanedFutures(self);
        self.reclaimIdlePipeEnds();
    }

    /// Phase 4, in safe builds: the stopped incarnation holds no entry of a
    /// process-owned kind.
    fn checkReaped(self: *const Backend) void {
        if (!std.debug.runtime_safety) return;
        std.debug.assert(lifecycle.countHeld(&self.resources, self.incarnation) == 0);
    }

    /// Record a `resource.leak` for each resource the application left open.
    fn inventoryLeaks(self: *Backend, node: usize) !bool {
        return lifecycle.leaks(self, &self.resources, node);
    }

    pub fn openFileHandle(
        self: *Backend,
        file_index: usize,
        read: bool,
        write: bool,
        lock: Io.File.Lock,
        lock_nonblocking: bool,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled })!Io.File {
        try self.fileLockRegistry().acquire(self, self.task_runtime, file_index, lock, lock_nonblocking);
        errdefer self.fileLockRegistry().release(self.task_runtime, file_index, lock);
        const file_state = try self.allocator.create(FileState);
        errdefer self.allocator.destroy(file_state);
        file_state.* = .{
            .target = .{ .file = file_index },
            .read = read,
            .write = write,
            .lock = lock,
            .open_id = self.nextOpenId(),
        };

        const handle = try self.createHandle(.{ .file = file_state });
        return .{
            .handle = handle,
            .flags = .{ .nonblocking = false },
        };
    }

    /// Change the lock a file handle holds; `.none` releases it. As with
    /// flock, a held lock is released before a different one is acquired.
    pub fn setFileLock(
        self: *Backend,
        handle: Io.File.Handle,
        lock: Io.File.Lock,
        nonblocking: bool,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled, FileLocksUnsupported, FileClosed })!void {
        const state = self.file(handle) orelse return error.FileClosed;
        if (state.closed) return error.FileClosed;
        const index = switch (state.target) {
            .file => |index| index,
            .directory => return error.FileLocksUnsupported,
        };
        if (state.lock == lock) return;
        if (state.lock != .none) {
            self.fileLockRegistry().release(self.task_runtime, index, state.lock);
            state.lock = .none;
        }
        try self.fileLockRegistry().acquire(self, self.task_runtime, index, lock, nonblocking);
        // Acquisition may block while another task closes this handle and frees
        // its state. Handles are never reused, so a fresh lookup is authoritative.
        const current = live: {
            if (self.file(handle)) |current| if (!current.closed) break :live current;
            self.fileLockRegistry().release(self.task_runtime, index, lock);
            return error.FileClosed;
        };
        // Another task may have locked this same handle during the wait. Keep
        // one lock per handle so close releases exactly what the registry holds.
        if (current.lock != .none) self.fileLockRegistry().release(self.task_runtime, index, current.lock);
        current.lock = lock;
    }

    pub fn downgradeFileLock(self: *Backend, state: *FileState) void {
        const index = switch (state.target) {
            .file => |index| index,
            .directory => return,
        };
        if (state.lock != .exclusive) return;
        self.fileLockRegistry().downgrade(self.task_runtime, index);
        state.lock = .shared;
    }

    pub fn releaseFileLock(self: *Backend, state: *const FileState) void {
        switch (state.target) {
            .file => |index| self.fileLockRegistry().release(self.task_runtime, index, state.lock),
            .directory => {},
        }
    }

    fn fileLockRegistry(self: *Backend) *FileLockRegistry {
        return &self.domainStorage().locks;
    }

    fn pathGate(self: *Backend) *PathGate {
        return &self.domainStorage().path_gate;
    }

    pub fn acquireFilePathLease(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().acquire(self, self.task_runtime, path);
    }

    pub fn releaseFilePathLease(self: *Backend, path: []const u8) void {
        self.pathGate().release(self, self.task_runtime, path);
    }

    /// Serializes data writes and length changes to one file, as a kernel's
    /// per-inode write lock does. Reads take only the path lease.
    pub fn lockFileWriter(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().lockExclusive(self, self.task_runtime, path);
    }

    pub fn unlockFileWriter(self: *Backend, path: []const u8) void {
        self.pathGate().unlockExclusive(self.task_runtime, path);
    }

    /// The name of an open file description's position lock. NUL cannot
    /// occur in a logical path, so it never names a file.
    pub const PositionLockName = struct {
        buffer: [32]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const PositionLockName) []const u8 {
            return self.buffer[0..self.len];
        }
    };

    fn positionLockName(open_id: u64) PositionLockName {
        var name: PositionLockName = .{};
        name.len = (std.fmt.bufPrint(&name.buffer, "\x00position:{d}", .{open_id}) catch unreachable).len;
        return name;
    }

    /// Serializes streaming reads, writes, and seeks on one open file
    /// description, as a kernel's file position lock does, so each one
    /// starts from the position the previous one left.
    pub fn lockFilePosition(self: *Backend, open_id: u64) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        const name = positionLockName(open_id);
        try self.pathGate().lockExclusive(self, self.task_runtime, name.slice());
    }

    pub fn unlockFilePosition(self: *Backend, open_id: u64) void {
        const name = positionLockName(open_id);
        self.pathGate().unlockExclusive(self.task_runtime, name.slice());
    }

    fn nextOpenId(self: *Backend) u64 {
        const gate = self.pathGate();
        gate.next_open_id += 1;
        return gate.next_open_id;
    }

    pub fn reserveFileMutationPaths(self: *Backend, first_path: []const u8, second_path: ?[]const u8) (std.mem.Allocator.Error || error{ ProcessKilled, Canceled })!void {
        if (!self.process_alive) return error.ProcessKilled;
        try self.pathGate().reserve(self, self.task_runtime, first_path, second_path);
    }

    pub fn releaseFileMutationPaths(self: *Backend, first_path: []const u8, second_path: ?[]const u8) void {
        self.pathGate().releaseReservation(self.task_runtime, first_path, second_path);
    }

    /// Reserve the current destination identity while the pathname gate prevents
    /// new opens. Return the identity so release cannot resolve a replaced path.
    pub fn reserveFileLockPath(self: *Backend, path: []const u8) (std.mem.Allocator.Error || error{WouldBlock})!?usize {
        const index = self.fileStore().find(self.disk, path) orelse return null;
        try self.fileLockRegistry().reserveIdentity(index);
        return index;
    }

    pub fn releaseFileLockReservation(self: *Backend, index: ?usize) void {
        if (index) |value| self.fileLockRegistry().releaseIdentityReservation(self.task_runtime, value);
    }

    pub fn openDirectoryFileHandle(self: *Backend, path: []const u8, inode: u64) std.mem.Allocator.Error!Io.File {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const file_state = try self.allocator.create(FileState);
        errdefer self.allocator.destroy(file_state);
        file_state.* = .{
            .target = .{ .directory = .{ .path = owned_path, .inode = inode } },
            .read = true,
            .write = false,
            .open_id = self.nextOpenId(),
        };

        const handle = try self.createHandle(.{ .file = file_state });
        return .{
            .handle = handle,
            .flags = .{ .nonblocking = false },
        };
    }
};

/// File metadata, locks, and path ownership of one storage domain. Hosts in
/// the same domain share them, as processes on one machine share a disk.
pub const DomainStorage = struct {
    files: FileStore = .{},
    locks: FileLockRegistry,
    path_gate: PathGate,
    /// The fault event of this domain's last power loss, which its later
    /// `DiskCrashed` errors are effects of.
    crash_fault: ?World.FaultRef = null,

    fn init(allocator: std.mem.Allocator) DomainStorage {
        return .{ .locks = .init(allocator), .path_gate = .init(allocator) };
    }

    /// The domain lost power. Cached metadata, tombstones included, is
    /// re-derived from disk truth on next touch: a crash can roll back an
    /// unsynced deletion, and the revived entry keeps its timestamps.
    pub fn crash(self: *DomainStorage, fault: ?World.FaultRef) void {
        for (self.files.files.items) |file_meta| file_meta.stale = true;
        self.crash_fault = fault;
    }

    fn deinit(self: *DomainStorage, allocator: std.mem.Allocator) void {
        self.files.deinit(allocator);
        self.locks.deinit();
        self.path_gate.deinit();
        self.* = undefined;
    }
};

pub const ProcessRegistry = struct {
    domains: []DomainStorage = &.{},
    allocator: std.mem.Allocator,
    backends: []Backend = &.{},
    listeners: std.ArrayList(ListenerRegistration) = .empty,
    next_futex_key: usize = 1,
    next_group_id: usize = 1,
    next_handle: usize = 1000,
    next_ephemeral_port: u16 = Backend.ephemeral_port_min,

    const ListenerRegistration = struct {
        backend: *Backend,
        handle: SocketHandle,
        address: Io.net.IpAddress,
    };

    pub fn init(allocator: std.mem.Allocator, domain_count: usize) std.mem.Allocator.Error!ProcessRegistry {
        const domains = try allocator.alloc(DomainStorage, domain_count);
        for (domains) |*domain| domain.* = .init(allocator);
        return .{
            .allocator = allocator,
            .domains = domains,
        };
    }

    pub fn deinit(self: *ProcessRegistry) void {
        for (self.domains) |*domain| domain.deinit(self.allocator);
        self.allocator.free(self.domains);
        self.listeners.deinit(self.allocator);
        self.* = undefined;
    }

    fn allocateHandle(self: *ProcessRegistry) SocketHandle {
        const handle = self.next_handle;
        self.next_handle += 1;
        return descriptor.fromId(handle);
    }

    fn allocateGroupId(self: *ProcessRegistry) usize {
        const id = self.next_group_id;
        self.next_group_id += 1;
        return id;
    }

    fn registerListener(
        self: *ProcessRegistry,
        backend: *Backend,
        handle: SocketHandle,
        address: Io.net.IpAddress,
    ) std.mem.Allocator.Error!void {
        try self.listeners.append(self.allocator, .{
            .backend = backend,
            .handle = handle,
            .address = address,
        });
    }

    fn unregisterListener(self: *ProcessRegistry, backend: *Backend, handle: SocketHandle) void {
        for (self.listeners.items, 0..) |entry, index| {
            if (entry.backend == backend and entry.handle == handle) {
                _ = self.listeners.swapRemove(index);
                return;
            }
        }
    }

    fn findOpenListener(self: *ProcessRegistry, address: *const Io.net.IpAddress) ?Backend.ListenerRef {
        for (self.listeners.items) |entry| {
            if (!Backend.listenerMatchesConnect(&entry.address, address)) continue;
            const listener = entry.backend.listener(entry.handle) orelse continue;
            if (listener.closed) continue;
            return .{
                .backend = entry.backend,
                .handle = entry.handle,
                .state = listener,
            };
        }
        return null;
    }

    fn findConflictingListener(self: *ProcessRegistry, address: *const Io.net.IpAddress) ?Backend.ListenerRef {
        for (self.listeners.items) |entry| {
            if (!Backend.listenerAddressesConflict(&entry.address, address)) continue;
            const listener = entry.backend.listener(entry.handle) orelse continue;
            if (listener.closed) continue;
            return .{
                .backend = entry.backend,
                .handle = entry.handle,
                .state = listener,
            };
        }
        return null;
    }
};

pub const ProcessRuntime = struct {
    allocator: std.mem.Allocator,
    world: *World,
    disk: disk_module.Disk,
    sector_size: u64,
    registry: ProcessRegistry,
    backends: []Backend,
    task_control: ?ProcessTaskControl = null,

    /// Every process on one shared storage domain.
    pub fn init(
        self: *ProcessRuntime,
        allocator: std.mem.Allocator,
        world: *World,
        disk: disk_module.Disk,
        sector_size: u64,
        process_count: usize,
    ) std.mem.Allocator.Error!void {
        const host_disks = try allocator.alloc(disk_module.Disk, process_count);
        defer allocator.free(host_disks);
        @memset(host_disks, disk);
        const host_domains = try allocator.alloc(usize, process_count);
        defer allocator.free(host_domains);
        @memset(host_domains, 0);
        try self.initDomains(allocator, world, host_disks, host_domains, 1, sector_size);
    }

    /// One process per host, each on its host's storage domain. Hosts with
    /// the same domain index share its disk, file metadata, and locks.
    pub fn initDomains(
        self: *ProcessRuntime,
        allocator: std.mem.Allocator,
        world: *World,
        host_disks: []const disk_module.Disk,
        host_domains: []const usize,
        domain_count: usize,
        sector_size: u64,
    ) std.mem.Allocator.Error!void {
        const process_count = host_disks.len;
        std.debug.assert(process_count > 0);
        std.debug.assert(process_count <= std.math.maxInt(ProcessId) + 1);
        std.debug.assert(host_domains.len == process_count);

        const backends = try allocator.alloc(Backend, process_count);
        errdefer allocator.free(backends);
        var registry = try ProcessRegistry.init(allocator, domain_count);
        errdefer registry.deinit();

        self.* = .{
            .allocator = allocator,
            .world = world,
            .disk = host_disks[0],
            .sector_size = sector_size,
            .registry = registry,
            .backends = backends,
        };
        self.registry.backends = backends;

        for (self.backends, 0..) |*backend, index| {
            backend.* = Backend.init(allocator, world, host_disks[index], sector_size);
            backend.storage_domain = host_domains[index];
            if (domain_count > 1) {
                const lowest = std.mem.indexOfScalar(usize, host_domains, host_domains[index]).?;
                backend.storage_domain_id = @intCast(lowest);
            }
            backend.attachProcessRegistry(&self.registry, @intCast(index));
        }
    }

    pub fn deinit(self: *ProcessRuntime) void {
        for (self.backends) |*backend| backend.task_runtime = null;
        for (self.backends) |*backend| backend.deinit();
        self.allocator.free(self.backends);
        self.registry.deinit();
        self.* = undefined;
    }

    pub fn backendForNode(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!*Backend {
        if (@as(usize, node) >= self.backends.len) return error.InvalidNode;
        return &self.backends[node];
    }

    /// Inventory application-owned handles without changing their lifetime.
    pub fn checkResources(self: *ProcessRuntime) !void {
        var leaked = false;
        for (self.backends, 0..) |*backend, node| {
            if (try backend.inventoryLeaks(node)) leaked = true;
        }
        if (leaked) return error.ResourceLeak;
    }

    /// Futex keys registered across every process, for tests.
    pub fn futexKeyCount(self: *const ProcessRuntime) usize {
        var count: usize = 0;
        for (self.backends) |*backend| count += backend.resources.futex_keys.items.len;
        return count;
    }

    pub fn io(self: *ProcessRuntime, node: network_module.NodeId) error{ InvalidNode, ProcessKilled }!Io {
        const backend = try self.backendForNode(node);
        if (!backend.processIsAlive()) return error.ProcessKilled;
        return backend.io();
    }

    pub fn revive(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!void {
        const backend = try self.backendForNode(node);
        backend.process_alive = true;
        backend.incarnation += 1;
    }

    pub fn processCount(self: *const ProcessRuntime) usize {
        return self.backends.len;
    }

    pub fn attachNetworkControl(self: *ProcessRuntime, control: network_module.AnyNetworkControl) void {
        for (self.backends) |*backend| backend.attachNetworkControl(control);
    }

    pub fn attachFutexWaitSet(self: *ProcessRuntime, wait_set: FutexWaitSet) void {
        for (self.backends) |*backend| backend.attachFutexWaitSet(wait_set);
    }

    pub fn attachTaskRuntime(self: *ProcessRuntime, runtime: TaskRuntime) void {
        for (self.backends, 0..) |*backend, index| {
            var process_runtime = runtime;
            process_runtime.process_id = @intCast(index);
            backend.attachTaskRuntime(process_runtime);
        }
    }

    pub fn attachProcessTaskControl(self: *ProcessRuntime, control: ProcessTaskControl) void {
        self.task_control = control;
    }

    pub fn streamWaitObserver(self: *ProcessRuntime) network_module.internal.StreamWaitObserver {
        return .{
            .ptr = self,
            .wake = wakeNetworkWaitersOpaque,
        };
    }

    pub fn socketNotifier(self: *ProcessRuntime) network_module.internal.SocketNotifier {
        return .{ .ptr = self, .notify = notifySocketOpaque };
    }

    fn notifySocketOpaque(ptr: *anyopaque, kind: network_module.internal.SocketNotifier.Kind, handle: u64) void {
        const self: *ProcessRuntime = @ptrCast(@alignCast(ptr));
        const backend = &self.backends[0];
        const key = switch (kind) {
            .connection => backend.connectionWaitKey(descriptor.fromId(handle)),
            .listener => backend.listenerWaitKey(descriptor.fromId(handle)),
        };
        if (backend.futex_wait_set) |wait_set| _ = wait_set.wake(key, std.math.maxInt(usize));
        for (self.backends) |*candidate| candidate.wakeBatchWaiters(handle);
    }

    fn wakeNetworkWaitersOpaque(ptr: *anyopaque) void {
        const self: *ProcessRuntime = @ptrCast(@alignCast(ptr));
        for (self.backends, 0..) |*backend, index| {
            backend.wakeConnectionsForNode(@intCast(index));
        }
    }

    pub fn onDiskCrash(self: *ProcessRuntime) void {
        self.onDomainCrash(null);
    }

    /// A power loss of one storage domain (or, with null, of every domain):
    /// the domain's cached state goes stale, then only its processes stop
    /// and lose their sockets.
    pub fn onDomainCrash(self: *ProcessRuntime, domain: ?usize) void {
        for (self.registry.domains, 0..) |*storage, index| {
            if (domain) |crashed| if (index != crashed) continue;
            // The domain's disk recorded its crash as the last fault.
            storage.crash(self.world.last_fault);
        }
        for (self.backends, 0..) |*backend, index| {
            if (domain) |crashed| if (backend.storage_domain != crashed) continue;
            self.stopProcess(@intCast(index), .crash);
        }
        self.reapEndedTasks();
        for (self.backends) |*backend| {
            if (domain) |crashed| if (backend.storage_domain != crashed) continue;
            backend.checkReaped();
        }
    }

    pub fn kill(self: *ProcessRuntime, node: network_module.NodeId) error{InvalidNode}!void {
        const backend = try self.backendForNode(node);
        self.stopProcess(node, .exit);
        self.reapEndedTasks();
        backend.checkReaped();
    }

    /// Phases 1 to 3 of `resources.zig` for one process.
    fn stopProcess(self: *ProcessRuntime, node: network_module.NodeId, how: Stop) void {
        const backend = &self.backends[node];
        backend.exit(how);
        self.killProcessTasks(node);
        backend.reapStopped(self.task_control);
    }

    fn reapEndedTasks(self: *ProcessRuntime) void {
        for (self.backends) |*backend| backend.reapEndedTasks(self.task_control);
    }

    fn killProcessTasks(self: *ProcessRuntime, process_id: ProcessId) void {
        if (self.task_control) |control| control.killProcess(process_id);
    }
};

const file_ops = file_module.Ops(Backend);
const pipe_ops = pipe_module.Ops(Backend);
const child_ops = child_module.Ops(Backend);
const futex_ops = futex_module.Ops(Backend);
const net_ops = net_module.Ops(Backend);
const net_udp_ops = @import("net_udp.zig").Ops(Backend);

pub fn deinitBackendOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const backend: *Backend = @ptrCast(@alignCast(ptr));
    backend.deinit();
    allocator.destroy(backend);
}

pub fn onDiskCrashOpaque(ptr: *anyopaque) void {
    const backend: *Backend = @ptrCast(@alignCast(ptr));
    backend.onDiskCrash();
}

pub fn deinitProcessRuntimeOpaque(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const runtime: *ProcessRuntime = @ptrCast(@alignCast(ptr));
    runtime.deinit();
    allocator.destroy(runtime);
}

pub fn onProcessRuntimeDiskCrashOpaque(ptr: *anyopaque) void {
    const runtime: *ProcessRuntime = @ptrCast(@alignCast(ptr));
    runtime.onDiskCrash();
}

fn simFileMemoryMapCreate(userdata: ?*anyopaque, _: Io.File, _: Io.File.MemoryMap.CreateOptions) Io.File.MemoryMap.CreateError!Io.File.MemoryMap {
    Backend.fromUserdata(userdata).unmodeled("memory_map");
    return error.AccessDenied;
}

fn simNetBindIp(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.BindOptions) Io.net.IpAddress.BindError!Io.net.Socket {
    return net_udp_ops.bind(Backend.fromUserdata(userdata), address.*, options);
}

/// Zero-copy file sends are not modeled. `Unimplemented` makes the standard
/// stream writer fall back to reading the file and writing its bytes, which
/// the simulated stream does model; any other error would reach the caller as
/// a failed send.
fn simNetWriteFile(
    userdata: ?*anyopaque,
    handle: Io.net.Socket.Handle,
    header: []const u8,
    file_reader: *Io.File.Reader,
    limit: Io.Limit,
) Io.net.Stream.Writer.WriteFileError!usize {
    _ = userdata;
    _ = handle;
    _ = header;
    _ = file_reader;
    _ = limit;
    return error.Unimplemented;
}

const sim_vtable: Io.VTable = .{
    .crashHandler = Io.noCrashHandler,

    .async = futures.simAsync,
    .concurrent = futures.simConcurrent,
    .await = futures.simAwait,
    .cancel = futures.simCancel,

    .groupAsync = futures.simGroupAsync,
    .groupConcurrent = futures.simGroupConcurrent,
    .groupAwait = futures.simGroupAwait,
    .groupCancel = futures.simGroupCancel,

    .recancel = futures.simRecancel,
    .swapCancelProtection = futures.simSwapCancelProtection,
    .checkCancel = futures.simCheckCancel,

    .futexWait = futex_ops.simFutexWait,
    .futexWaitUncancelable = futex_ops.simFutexWaitUncancelable,
    .futexWake = futex_ops.simFutexWake,

    .operate = batch.simOperate,
    .batchAwaitAsync = batch.simBatchAwaitAsync,
    .batchAwaitConcurrent = batch.simBatchAwaitConcurrent,
    .batchCancel = batch.simBatchCancel,

    .dirCreateDir = file_ops.simDirCreateDir,
    .dirCreateDirPath = file_ops.simDirCreateDirPath,
    .dirCreateDirPathOpen = file_ops.simDirCreateDirPathOpen,
    .dirOpenDir = file_ops.simDirOpenDir,
    .dirStat = file_ops.simDirStat,
    .dirStatFile = file_ops.simDirStatFile,
    .dirAccess = file_ops.simDirAccess,
    .dirCreateFile = file_ops.simDirCreateFile,
    .dirCreateFileAtomic = file_ops.simDirCreateFileAtomic,
    .dirOpenFile = file_ops.simDirOpenFile,
    .dirClose = file_ops.simDirClose,
    .dirRead = file_ops.simDirRead,
    .dirRealPath = file_ops.simDirRealPath,
    .dirRealPathFile = file_ops.simDirRealPathFile,
    .dirDeleteFile = file_ops.simDirDeleteFile,
    .dirDeleteDir = file_ops.simDirDeleteDir,
    .dirRename = file_ops.simDirRename,
    .dirRenamePreserve = file_ops.simDirRenamePreserve,
    .dirSymLink = file_ops.simDirSymLink,
    .dirReadLink = file_ops.simDirReadLink,
    .dirSetOwner = file_ops.simDirSetOwner,
    .dirSetFileOwner = file_ops.simDirSetFileOwner,
    .dirSetPermissions = file_ops.simDirSetPermissions,
    .dirSetFilePermissions = file_ops.simDirSetFilePermissions,
    .dirSetTimestamps = file_ops.simDirSetTimestamps,
    .dirHardLink = file_ops.simDirHardLink,

    .fileStat = file_ops.simFileStat,
    .fileLength = file_ops.simFileLength,
    .fileClose = file_ops.simFileClose,
    .fileWritePositional = file_ops.simFileWritePositional,
    .fileWriteFileStreaming = Io.noFileWriteFileStreaming,
    .fileWriteFilePositional = Io.noFileWriteFilePositional,
    .fileReadPositional = file_ops.simFileReadPositional,
    .fileSeekBy = file_ops.simFileSeekBy,
    .fileSeekTo = file_ops.simFileSeekTo,
    .fileSync = file_ops.simFileSync,
    .fileIsTty = Io.unreachableFileIsTty,
    .fileEnableAnsiEscapeCodes = Io.unreachableFileEnableAnsiEscapeCodes,
    .fileSupportsAnsiEscapeCodes = Io.unreachableFileSupportsAnsiEscapeCodes,
    .fileSetLength = file_ops.simFileSetLength,
    .fileSetOwner = file_ops.simFileSetOwner,
    .fileSetPermissions = file_ops.simFileSetPermissions,
    .fileSetTimestamps = file_ops.simFileSetTimestamps,
    .fileLock = file_ops.simFileLock,
    .fileTryLock = file_ops.simFileTryLock,
    .fileUnlock = file_ops.simFileUnlock,
    .fileDowngradeLock = file_ops.simFileDowngradeLock,
    .fileRealPath = file_ops.simFileRealPath,
    .fileHardLink = file_ops.simFileHardLink,

    .fileMemoryMapCreate = simFileMemoryMapCreate,
    .fileMemoryMapDestroy = Io.unreachableFileMemoryMapDestroy,
    .fileMemoryMapSetLength = Io.unreachableFileMemoryMapSetLength,
    .fileMemoryMapRead = Io.unreachableFileMemoryMapRead,
    .fileMemoryMapWrite = Io.unreachableFileMemoryMapWrite,

    .processExecutableOpen = Io.failingProcessExecutableOpen,
    .processExecutablePath = Io.failingProcessExecutablePath,
    .lockStderr = Io.unreachableLockStderr,
    .tryLockStderr = Io.noTryLockStderr,
    .unlockStderr = Io.unreachableUnlockStderr,
    .processCurrentPath = Io.failingProcessCurrentPath,
    .processSetCurrentDir = Io.failingProcessSetCurrentDir,
    .processSetCurrentPath = Io.failingProcessSetCurrentPath,
    .processReplace = Io.failingProcessReplace,
    .processSpawn = if (child_module.supported) child_ops.spawn else Io.failingProcessSpawn,
    .childWait = if (child_module.supported) child_ops.wait else Io.unreachableChildWait,
    .childKill = if (child_module.supported) child_ops.kill else Io.unreachableChildKill,

    .progressParentFile = Io.failingProgressParentFile,
    .inheritParentDir = Io.failingInheritParentDir,
    .inheritParentFile = Io.failingInheritParentFile,

    .random = simRandom,
    .randomSecure = simRandomSecure,

    .now = simNow,
    .clockResolution = simClockResolution,
    .sleep = simSleep,

    .netListenIp = net_ops.simNetListenIp,
    .netAccept = net_ops.simNetAccept,
    .netBindIp = simNetBindIp,
    .netConnectIp = net_ops.simNetConnectIp,
    .netListenUnix = net_ops.simNetListenUnix,
    .netConnectUnix = net_ops.simNetConnectUnix,
    .netSocketCreatePair = Io.failingNetSocketCreatePair,
    .netWriteFile = simNetWriteFile,
    .netClose = net_ops.simNetClose,
    .netShutdown = net_ops.simNetShutdown,
    .netInterfaceNameResolve = Io.failingNetInterfaceNameResolve,
    .netInterfaceName = Io.unreachableNetInterfaceName,
    .netLookup = net_ops.simNetLookup,
};

fn worldFromUserdata(userdata: ?*anyopaque) *World {
    return Backend.fromUserdata(userdata).world;
}

fn simRandom(userdata: ?*anyopaque, buffer: []u8) void {
    worldFromUserdata(userdata).randomBytes(buffer) catch |err| switch (err) {
        // The infallible std.Io ABI cannot return replay errors. The world has
        // latched the diagnostic and the runner reports it after application
        // cleanup; the generated bytes remain initialized for this call.
        error.DecisionReplayDiverged => {},
        else => @panic("failed to record simulated io random"),
    };
}

fn simRandomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    simRandom(userdata, buffer);
}

fn simNow(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    if (!Backend.supportsClock(clock)) return .zero;
    const backend = Backend.fromUserdata(userdata);
    return .fromNanoseconds(@intCast(backend.world.hostClockNow(backend.clockHost(), clock)));
}

fn simClockResolution(userdata: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    if (!Backend.supportsClock(clock)) return error.ClockUnavailable;
    const world = worldFromUserdata(userdata);
    return .fromNanoseconds(@intCast(world.clock().tick_ns));
}

fn simSleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const backend = Backend.fromUserdata(userdata);
    if (!backend.processIsAlive()) return error.Canceled;
    // A cancellation point delivers an armed request even for zero-length
    // sleeps that would return without parking.
    if (backend.task_runtime) |runtime| {
        if (runtime.takeCancelRequest()) return error.Canceled;
    }
    const world = backend.world;
    if (timeout == .none or !Backend.supportsClock(clocks_module.baseClock(timeout))) return;
    var deadline: clocks_module.Deadline = undefined;
    backend.armDeadline(&deadline, timeout);
    defer backend.disarmDeadline(&deadline);
    if (deadline.expired(world.now())) return;

    if (backend.futex_wait_set) |wait_set| {
        // All sleepers share one wait key, so a wake on that key (nothing
        // issues one today) must not end a sleep early. Re-park until the
        // deadline, which a clock fault may move, has actually passed.
        while (!deadline.expired(world.now())) {
            switch (wait_set.blockUntilDeadline(backend.sleepWaitKey(), &deadline, true)) {
                .woken, .timed_out => {},
                .canceled, .failed => return error.Canceled,
            }
        }
        return;
    }

    const at = deadline.trueNs() orelse return error.Canceled;
    const duration_ns = world.clock().ceilDuration(at - world.now());
    world.runFor(duration_ns) catch @panic("failed to record simulated sleep");
}
