//! Task and group records, collector lifetimes and cancellation. Exit
//! hooks run from the backend's ordered resource table.
const std = @import("std");
const Io = std.Io;
const Backend = @import("backend.zig").Backend;
const resources = @import("resources.zig");
const ResourceOwner = resources.Owner;
const Scope = resources.Scope;
const Stop = resources.Stop;
const futex_module = @import("futex.zig");
const child_ops = @import("child.zig").Ops(Backend);

pub const FutureKind = struct {
    pub const field = "async_futures";
    pub const Entry = *AsyncFuture;
    pub const scope: Scope = .collector;

    /// Unblock awaiters with a zeroed result; the record stays until
    /// collected.
    pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
        for (column.items) |future| future.cancelForKill();
    }

    pub fn deinit_entry(backend: *Backend, future: Entry) void {
        future.destroy(backend.allocator);
    }
};

pub const AsyncClosureKind = struct {
    pub const field = "async_closures";
    pub const Entry = *AsyncClosure;
    pub const scope: Scope = .task;

    pub fn release(backend: *Backend, closure: Entry) void {
        closure.destroy(backend.allocator);
    }

    pub const deinit_entry = release;
};

pub const GroupClosureKind = struct {
    pub const field = "group_closures";
    pub const Entry = *GroupClosure;
    pub const scope: Scope = .task;

    /// Detach every member from its group, completing the group.
    pub fn exit(_: *Backend, column: *std.ArrayList(Entry), _: Stop) void {
        for (column.items) |closure| closure.cancelForKill();
    }

    /// A member still attached to its group finishes on its own path.
    pub fn reapable(closure: Entry) bool {
        return closure.state == null;
    }

    pub fn release(backend: *Backend, closure: Entry) void {
        closure.destroy(backend.allocator);
    }

    pub const deinit_entry = release;
};

pub const GroupStateKind = struct {
    pub const field = "group_states";
    pub const Entry = *GroupState;
    pub const scope: Scope = .process;

    /// Release completed groups while their owning task stacks are still
    /// mapped; a task killed inside `Group.await` never resumes to
    /// release its state itself.
    pub fn exit(backend: *Backend, _: *std.ArrayList(Entry), _: Stop) void {
        releaseCompletedGroupStatesForKill(backend);
    }

    pub fn deinit_entry(backend: *Backend, state: Entry) void {
        backend.allocator.destroy(state);
    }
};

pub const FutureWaitKind = struct {
    pub const field = "future_waits";
    pub const Entry = FutureWait;
    pub const scope: Scope = .task;

    pub fn release(_: *Backend, _: Entry) void {}
};

pub const FutureWait = struct {
    owner: ResourceOwner,
    future: *AsyncFuture,
};

/// The program that started a task other than a program's main task,
/// if one did.
pub fn taskProgram(self: *Backend, task_id: u64) ?i64 {
    for (self.resources.async_futures.items) |future| {
        if (future.task_id == task_id and !future.done) return future.program;
    }
    for (self.resources.group_closures.items) |closure| {
        if (closure.task_id == task_id) return closure.program;
    }
    return null;
}

/// Cancels the tasks that the program with `pid` started, as its exit
/// or a fatal signal ends its threads. The children it spawned are
/// processes of their own and run on.
pub fn cancelProgramTasks(self: *Backend, pid: i64) void {
    const runtime = self.task_runtime orelse return;
    for (self.resources.async_futures.items) |future| {
        if (future.program == pid and !future.done) runtime.requestCancel(future.task_id);
    }
    for (self.resources.group_closures.items) |closure| {
        if (closure.program == pid and closure.task_id != std.math.maxInt(u64)) runtime.requestCancel(closure.task_id);
    }
}

/// A program is a process of its own, even when a child spawned it.
pub fn detachProgramMain(_: *Backend, any_future: *Io.AnyFuture) u64 {
    const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
    future.program = null;
    return future.task_id;
}

/// Wait on task IDs, never on a pointer that another worker can collect.
/// Rescan after each suspension as the task tables can move or shrink.
pub fn finishProgramTasks(self: *Backend, pid: i64) void {
    const runtime = self.task_runtime orelse return;
    self.cancelProgramTasks(pid);
    while (self.processIsAlive()) {
        const key = programCompletionKey(self, pid) orelse return;
        runtime.block(key);
    }
}

fn programCompletionKey(self: *Backend, pid: i64) ?usize {
    for (self.resources.async_futures.items) |future| {
        if (future.program == pid and !future.done) return future.completionKey();
    }
    for (self.resources.group_closures.items) |closure| {
        if (closure.program != pid or closure.task_id == std.math.maxInt(u64)) continue;
        closure.joining_program = true;
        return futex_module.waitKey(.task, @intCast(closure.task_id));
    }
    return null;
}

/// Requests cancellation of the future's task without waiting for it.
pub fn requestFutureCancel(_: *Backend, any_future: *Io.AnyFuture) void {
    requestCancel(@ptrCast(@alignCast(any_future)));
}

/// Waits until the future's task has finished, without collecting its
/// result. Unlike `await`, a canceled wait leaves the task running.
pub fn waitFutureDone(self: *Backend, any_future: *Io.AnyFuture, cancelable: bool) Io.Cancelable!void {
    const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
    const wait: FutureWait = .{ .owner = self.taskOwner(), .future = future };
    self.resources.future_waits.append(self.allocator, wait) catch {
        // Unregistered, the wait could outlive the record; keep it.
        future.pinned = true;
        return waitDone(future, if (cancelable) .cancelable else .uncancelable);
    };
    defer {
        for (self.resources.future_waits.items, 0..) |entry, index| {
            if (entry.future == future and std.meta.eql(entry.owner, wait.owner)) {
                _ = self.resources.future_waits.swapRemove(index);
                break;
            }
        }
        reclaimOrphanedFutures(self);
    }
    try waitDone(future, if (cancelable) .cancelable else .uncancelable);
}

/// Marks a future whose collector is gone, such as the future of a
/// child that a node stop discarded. It is freed once it is done and
/// nothing waits on it.
pub fn orphanFuture(_: *Backend, any_future: *Io.AnyFuture) void {
    const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
    future.orphaned = true;
}

pub fn reclaimOrphanedFutures(self: *Backend) void {
    var index: usize = 0;
    next: while (index < self.resources.async_futures.items.len) {
        const future = self.resources.async_futures.items[index];
        if (!future.orphaned or future.pinned or !future.done) {
            index += 1;
            continue;
        }
        for (self.resources.future_waits.items) |wait| {
            if (wait.future == future) {
                index += 1;
                continue :next;
            }
        }
        _ = self.resources.async_futures.swapRemove(index);
        future.destroy(self.allocator);
    }
}

fn releaseCompletedGroupStatesForKill(self: *Backend) void {
    // `killProcessTasks` destroys suspended fibers immediately after this
    // backend teardown returns. Clear completed group tokens while their
    // owning task stacks are still mapped; a task killed inside
    // `Group.await` will never resume to release its state itself.
    var index: usize = 0;
    while (index < self.resources.group_states.items.len) {
        const state = self.resources.group_states.items[index];
        if (!state.done) {
            index += 1;
            continue;
        }
        releaseGroupState(state);
    }
}

/// Heap record backing one spawned `Io.async`/`Io.concurrent` task.
///
/// Context and result are stored out-of-line because the caller's context
/// buffer expires when the vtable call returns, while the result must
/// survive until `await`/`cancel` collects it.
const AlignedStorage = struct {
    bytes: []u8,
    alignment: std.mem.Alignment,

    fn create(
        allocator: std.mem.Allocator,
        len: usize,
        alignment: std.mem.Alignment,
    ) error{OutOfMemory}!AlignedStorage {
        if (len == 0) {
            const address = alignment.backward(std.math.maxInt(usize));
            return .{
                .bytes = @as([*]u8, @ptrFromInt(address))[0..0],
                .alignment = alignment,
            };
        }
        const ptr = allocator.rawAlloc(len, alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        return .{ .bytes = ptr[0..len], .alignment = alignment };
    }

    fn destroy(self: AlignedStorage, allocator: std.mem.Allocator) void {
        if (self.bytes.len == 0) return;
        allocator.rawFree(self.bytes, self.alignment, @returnAddress());
    }
};

pub const GroupState = struct {
    owner: ResourceOwner,
    backend: *Backend,
    group: *Io.Group,
    id: usize,
    // Members are linked in monotonic task-ID order only after spawn
    // succeeds. Cancellation neither allocates nor sorts during teardown.
    members: std.DoublyLinkedList = .{},
    done: bool = false,

    fn completionKey(self: *const GroupState) usize {
        return futex_module.waitKey(.group, self.id);
    }

    fn addTask(self: *GroupState, closure: *GroupClosure) void {
        self.members.append(&closure.member);
        self.done = false;
    }

    fn completeTask(self: *GroupState, closure: *GroupClosure) void {
        self.members.remove(&closure.member);
        if (self.members.first != null) return;
        self.done = true;
        if (self.backend.task_runtime) |runtime| {
            _ = runtime.wake(self.completionKey(), std.math.maxInt(usize));
        }
    }
};

pub const GroupClosure = struct {
    /// The member task, once spawned.
    owner: ResourceOwner,
    backend: *Backend,
    state: ?*GroupState,
    member: std.DoublyLinkedList.Node = .{},
    task_id: u64 = std.math.maxInt(u64),
    /// The simulated program whose task started this one, which it
    /// belongs to as a thread belongs to its process.
    program: ?i64 = null,
    joining_program: bool = false,
    start: *const fn (context: *const anyopaque) void,
    context: AlignedStorage,

    fn create(
        backend: *Backend,
        state: *GroupState,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque) void,
    ) error{OutOfMemory}!*GroupClosure {
        const closure = try backend.allocator.create(GroupClosure);
        errdefer backend.allocator.destroy(closure);
        const context_copy = try AlignedStorage.create(
            backend.allocator,
            context.len,
            context_alignment,
        );
        errdefer context_copy.destroy(backend.allocator);
        @memcpy(context_copy.bytes, context);
        closure.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .state = state,
            .start = start,
            .context = context_copy,
        };
        return closure;
    }

    fn fromMember(node: *std.DoublyLinkedList.Node) *GroupClosure {
        // On 32-bit targets a list node may have weaker alignment than
        // its enclosing closure. Every member is embedded in a closure.
        return @alignCast(@fieldParentPtr("member", node));
    }

    fn destroy(self: *GroupClosure, allocator: std.mem.Allocator) void {
        self.context.destroy(allocator);
        allocator.destroy(self);
    }

    fn cancelForKill(self: *GroupClosure) void {
        const state = self.state orelse return;
        self.state = null;
        state.completeTask(self);
    }

    fn run(raw: *anyopaque) void {
        const closure: *GroupClosure = @ptrCast(@alignCast(raw));
        closure.start(closure.context.bytes.ptr);
        if (closure.state) |state| state.completeTask(closure);
        closure.state = null;
        if (closure.joining_program) {
            const runtime = closure.backend.task_runtime.?;
            _ = runtime.wake(futex_module.waitKey(.task, @intCast(closure.task_id)), 1);
        }
        releaseGroupClosure(closure);
    }
};

/// Stable result record returned through `Io.AnyFuture`.
///
/// Process kill completes the record with a zero value, but it must remain
/// valid until a caller collects it through `await` or `cancel`.
pub const AsyncFuture = struct {
    owner: ResourceOwner,
    backend: *Backend,
    task_id: u64 = 0,
    /// As `GroupClosure.program`.
    program: ?i64 = null,
    done: bool = false,
    result: AlignedStorage,
    cancel_acknowledged: bool = false,
    /// No caller can collect the record any more.
    orphaned: bool = false,
    /// An unregistered wait may still read the record.
    pinned: bool = false,

    fn create(
        backend: *Backend,
        result_len: usize,
        result_alignment: std.mem.Alignment,
    ) error{OutOfMemory}!*AsyncFuture {
        const future = try backend.allocator.create(AsyncFuture);
        errdefer backend.allocator.destroy(future);
        const result = try AlignedStorage.create(backend.allocator, result_len, result_alignment);
        errdefer result.destroy(backend.allocator);

        future.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .result = result,
        };
        return future;
    }

    fn destroy(self: *AsyncFuture, allocator: std.mem.Allocator) void {
        self.result.destroy(allocator);
        allocator.destroy(self);
    }

    fn completionKey(self: *const AsyncFuture) usize {
        return futex_module.waitKey(.task, @intCast(self.task_id));
    }

    /// Publish cancellation completion for a future whose task was killed.
    ///
    /// `std.Io`'s single-future ABI has no cancellation error channel here, so
    /// the least surprising simulator behavior is to unblock awaiters with a
    /// zeroed result after the owning process has been killed.
    fn cancelForKill(self: *AsyncFuture) void {
        if (self.done) return;
        @memset(self.result.bytes, 0);
        self.done = true;
        if (self.backend.task_runtime) |runtime| {
            _ = runtime.wake(self.completionKey(), std.math.maxInt(usize));
        }
    }
};

/// Execution-only state for one scheduled async task.
///
/// Unlike `AsyncFuture`, this closure is not exposed to the caller. Its copied
/// context can therefore be reclaimed as soon as the task completes or a
/// process kill retires the task before it resumes.
pub const AsyncClosure = struct {
    /// The task that runs it, once spawned.
    owner: ResourceOwner,
    backend: *Backend,
    future: *AsyncFuture,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    context: AlignedStorage,

    fn create(
        backend: *Backend,
        future: *AsyncFuture,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) error{OutOfMemory}!*AsyncClosure {
        const closure = try backend.allocator.create(AsyncClosure);
        errdefer backend.allocator.destroy(closure);
        const context_copy = try AlignedStorage.create(backend.allocator, context.len, context_alignment);
        errdefer context_copy.destroy(backend.allocator);
        @memcpy(context_copy.bytes, context);
        closure.* = .{
            .owner = backend.processOwner(),
            .backend = backend,
            .future = future,
            .start = start,
            .context = context_copy,
        };
        return closure;
    }

    fn destroy(self: *AsyncClosure, allocator: std.mem.Allocator) void {
        self.context.destroy(allocator);
        allocator.destroy(self);
    }

    /// Task entry: run the user function, then publish completion and release
    /// the task-only closure while the future waits for collection.
    fn run(raw: *anyopaque) void {
        const closure: *AsyncClosure = @ptrCast(@alignCast(raw));
        const future = closure.future;
        const backend = closure.backend;
        closure.start(closure.context.bytes.ptr, future.result.bytes.ptr);
        const runtime = backend.task_runtime orelse unreachable;
        future.cancel_acknowledged = runtime.cancelAcknowledged();
        future.done = true;
        _ = runtime.wake(future.completionKey(), std.math.maxInt(usize));
        releaseAsyncClosure(closure);
    }
};

pub fn simAsync(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    const backend = Backend.fromUserdata(userdata);
    if (!backend.processIsAlive()) {
        @memset(result, 0);
        return null;
    }
    return simConcurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
        // No task runtime attached: run eagerly on the caller, preserving
        // `async` semantics (concurrency is optional for it).
        start(context.ptr, result.ptr);
        return null;
    };
}

const AcquiredGroupState = struct {
    state: *GroupState,
    created: bool,
};

fn acquireGroupState(backend: *Backend, group: *Io.Group) error{OutOfMemory}!AcquiredGroupState {
    if (group.token.load(.acquire)) |token| {
        return .{ .state = @ptrCast(@alignCast(token)), .created = false };
    }

    const state = try backend.allocator.create(GroupState);
    errdefer backend.allocator.destroy(state);
    state.* = .{
        .owner = backend.processOwner(),
        .backend = backend,
        .group = group,
        .id = backend.allocateGroupId(),
    };
    try backend.resources.group_states.append(backend.allocator, state);
    errdefer _ = backend.resources.group_states.pop();

    if (group.token.cmpxchgStrong(null, @ptrCast(state), .acq_rel, .acquire)) |token| {
        _ = backend.resources.group_states.pop();
        backend.allocator.destroy(state);
        return .{ .state = @ptrCast(@alignCast(token)), .created = false };
    }
    return .{ .state = state, .created = true };
}

fn releaseGroupState(state: *GroupState) void {
    const backend = state.backend;
    state.group.token.store(null, .release);
    for (backend.resources.group_states.items, 0..) |candidate, index| {
        if (candidate == state) {
            _ = backend.resources.group_states.swapRemove(index);
            break;
        }
    }
    backend.allocator.destroy(state);
}

/// Give up a group whose members cannot make further progress because the
/// scheduler has entered a terminal failure state. The closures can outlive
/// the public group token during backend teardown, so sever their pointers
/// before releasing the shared state.
fn abandonGroupState(state: *GroupState) void {
    while (state.members.popFirst()) |node| {
        const closure = GroupClosure.fromMember(node);
        closure.state = null;
    }
    releaseGroupState(state);
}

fn spawnGroupTask(
    backend: *Backend,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    if (!backend.processIsAlive() or child_ops.callerExiting(backend)) return error.ConcurrencyUnavailable;
    const runtime = backend.task_runtime orelse return error.ConcurrencyUnavailable;
    const acquired = acquireGroupState(backend, group) catch return error.ConcurrencyUnavailable;
    errdefer if (acquired.created) releaseGroupState(acquired.state);

    const closure = GroupClosure.create(
        backend,
        acquired.state,
        context,
        context_alignment,
        start,
    ) catch return error.ConcurrencyUnavailable;
    errdefer closure.destroy(backend.allocator);

    backend.resources.group_closures.append(backend.allocator, closure) catch
        return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.group_closures.pop();

    closure.program = backend.callerPid();
    closure.task_id = try runtime.spawn(GroupClosure.run, closure);
    closure.owner.task = closure.task_id;
    acquired.state.addTask(closure);
}

pub fn simGroupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    const backend = Backend.fromUserdata(userdata);
    if (!backend.processIsAlive()) return;
    spawnGroupTask(backend, group, context, context_alignment, start) catch {
        start(context.ptr);
    };
}

pub fn simGroupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    try spawnGroupTask(
        Backend.fromUserdata(userdata),
        group,
        context,
        context_alignment,
        start,
    );
}

pub fn simGroupAwait(
    userdata: ?*anyopaque,
    group: *Io.Group,
    token: *anyopaque,
) Io.Cancelable!void {
    const backend = Backend.fromUserdata(userdata);
    const state: *GroupState = @ptrCast(@alignCast(token));
    std.debug.assert(state.backend == backend);
    std.debug.assert(state.group == group);
    const runtime = backend.task_runtime orelse unreachable;
    var canceled = false;

    if (!state.done) {
        if (runtime.inTask()) {
            const wait_set = backend.futex_wait_set orelse unreachable;
            while (!state.done) {
                if (canceled) {
                    runtime.block(state.completionKey());
                    continue;
                }
                switch (wait_set.blockUntilCancelable(state.completionKey(), null)) {
                    .woken => {},
                    .timed_out => unreachable,
                    .failed => {
                        canceled = true;
                        requestGroupCancel(backend, state);
                    },
                    .canceled => {
                        canceled = true;
                        requestGroupCancel(backend, state);
                    },
                }
            }
        } else {
            runtime.runUntilDone(&state.done) catch {
                return error.Canceled;
            };
        }
    }
    releaseGroupState(state);
    if (canceled) return error.Canceled;
}

pub fn simGroupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    const backend = Backend.fromUserdata(userdata);
    const state: *GroupState = @ptrCast(@alignCast(token));
    std.debug.assert(state.backend == backend);
    std.debug.assert(state.group == group);

    if (!state.done) requestGroupCancel(backend, state);
    // A terminal scheduler failure is reported through Group.await's narrow
    // cancellation channel. Group.cancel itself cannot return an error, so
    // detach the unreachable members and still satisfy its token-clearing
    // contract instead of panicking while the runner reports the deadlock.
    simGroupAwait(userdata, group, token) catch {
        if (group.token.load(.acquire)) |active_token| {
            if (active_token == token) abandonGroupState(state);
        }
    };
}

/// Arm cancellation requests on every live member of `state`, in ascending
/// task order so delivery is deterministic regardless of spawn interleaving.
fn requestGroupCancel(backend: *Backend, state: *GroupState) void {
    const runtime = backend.task_runtime orelse return;

    var cursor = state.members.first;
    while (cursor) |node| : (cursor = node.next) {
        const closure = GroupClosure.fromMember(node);
        runtime.requestCancel(closure.task_id);
    }
}

pub fn simConcurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const backend = Backend.fromUserdata(userdata);
    if (!backend.processIsAlive() or child_ops.callerExiting(backend)) return error.ConcurrencyUnavailable;
    const runtime = backend.task_runtime orelse return error.ConcurrencyUnavailable;

    const future = AsyncFuture.create(
        backend,
        result_len,
        result_alignment,
    ) catch return error.ConcurrencyUnavailable;
    errdefer future.destroy(backend.allocator);

    backend.resources.async_futures.append(backend.allocator, future) catch return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.async_futures.pop();

    const closure = AsyncClosure.create(
        backend,
        future,
        context,
        context_alignment,
        start,
    ) catch return error.ConcurrencyUnavailable;
    errdefer closure.destroy(backend.allocator);

    backend.resources.async_closures.append(backend.allocator, closure) catch return error.ConcurrencyUnavailable;
    errdefer _ = backend.resources.async_closures.pop();

    // A cooperative task is a unit of concurrency in the deterministic
    // simulation: it makes progress whenever the caller suspends, which is
    // what `concurrent` requires of single-threaded executors.
    future.program = backend.callerPid();
    future.task_id = try runtime.spawn(AsyncClosure.run, closure);
    closure.owner.task = future.task_id;
    return @ptrCast(future);
}

pub fn simAwait(
    userdata: ?*anyopaque,
    any_future: *Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    _ = result_alignment;
    _ = Backend.fromUserdata(userdata);
    awaitFuture(any_future, result, true);
}

fn awaitFuture(any_future: *Io.AnyFuture, result: []u8, cancelable: bool) void {
    const future: *AsyncFuture = @ptrCast(@alignCast(any_future));
    waitDone(future, if (cancelable) .forward else .uncancelable) catch unreachable;
    @memcpy(result, future.result.bytes[0..result.len]);
    releaseFuture(future);
}

const WaitMode = enum {
    uncancelable,
    /// Returns `error.Canceled` and leaves the task running.
    cancelable,
    /// Forwards the cancellation to the task and keeps waiting, as `await`
    /// does.
    forward,
};

fn waitDone(future: *AsyncFuture, mode: WaitMode) Io.Cancelable!void {
    if (future.done) return;
    // A future exists only when `async` or `concurrent` found a runtime.
    const runtime = future.backend.task_runtime orelse unreachable;
    if (!runtime.inTask()) {
        runtime.runUntilDone(&future.done) catch runtime.abortFailed();
        return;
    }
    var forwarded = false;
    while (!future.done) {
        if (mode == .uncancelable or forwarded) {
            runtime.block(future.completionKey());
            continue;
        }
        runtime.blockCancelable(future.completionKey()) catch |err| switch (err) {
            error.Canceled => switch (mode) {
                .cancelable => return error.Canceled,
                .forward => {
                    forwarded = true;
                    runtime.requestCancel(future.task_id);
                },
                .uncancelable => unreachable,
            },
            error.SchedulerFailed => runtime.abortFailed(),
        };
    }
    // Await transfers cancellation responsibility to the child only
    // when it acknowledges the request, matching std.Io.Threaded.
    if (forwarded and !future.cancel_acknowledged) runtime.recancel();
}

fn requestCancel(future: *AsyncFuture) void {
    if (future.done) return;
    // The task receives `error.Canceled` at its next cancellation point;
    // cooperative tasks cannot be preempted mid-run, so a task that never
    // reaches one runs to completion.
    const runtime = future.backend.task_runtime orelse unreachable;
    runtime.requestCancel(future.task_id);
}

pub fn simCancel(
    userdata: ?*anyopaque,
    any_future: *Io.AnyFuture,
    result: []u8,
    result_alignment: std.mem.Alignment,
) void {
    requestCancel(@ptrCast(@alignCast(any_future)));
    _ = userdata;
    _ = result_alignment;
    // Explicit cancel joins without consuming the caller's cancellation.
    awaitFuture(any_future, result, false);
}

fn releaseFuture(future: *AsyncFuture) void {
    const backend = future.backend;
    for (backend.resources.async_futures.items, 0..) |candidate, index| {
        if (candidate == future) {
            _ = backend.resources.async_futures.swapRemove(index);
            break;
        }
    }
    future.destroy(backend.allocator);
}

fn releaseAsyncClosure(closure: *AsyncClosure) void {
    const backend = closure.backend;
    for (backend.resources.async_closures.items, 0..) |candidate, index| {
        if (candidate == closure) {
            _ = backend.resources.async_closures.swapRemove(index);
            closure.destroy(backend.allocator);
            return;
        }
    }
    unreachable;
}

fn releaseGroupClosure(closure: *GroupClosure) void {
    const backend = closure.backend;
    for (backend.resources.group_closures.items, 0..) |candidate, index| {
        if (candidate == closure) {
            _ = backend.resources.group_closures.swapRemove(index);
            break;
        }
    }
    closure.destroy(backend.allocator);
}

pub fn simRecancel(userdata: ?*anyopaque) void {
    const backend = Backend.fromUserdata(userdata);
    // Without a scheduler there are no cancelable tasks, so cancellation
    // checks stay inert instead of asserting.
    const runtime = backend.task_runtime orelse return;
    runtime.recancel();
}

pub fn simSwapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const backend = Backend.fromUserdata(userdata);
    const runtime = backend.task_runtime orelse return .unblocked;
    return runtime.swapCancelProtection(new);
}

pub fn simCheckCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const backend = Backend.fromUserdata(userdata);
    const runtime = backend.task_runtime orelse return;
    if (runtime.takeCancelRequest()) return error.Canceled;
}
