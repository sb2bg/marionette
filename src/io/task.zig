//! Type-erased cooperative task runtime seam for the `std.Io` backend.
//!
//! The backend implements `Io.async`/`Io.concurrent`/`Io.await` against this
//! interface so the scheduler can depend on the io module without a cycle.
//! `TaskScheduler.taskRuntime` provides the deterministic implementation.

const std = @import("std");

/// Logical process identifier used by the task/runtime seam.
///
/// This intentionally mirrors `network.NodeId` without importing the network
/// module here; `env.zig` imports both network and io task interfaces.
pub const ProcessId = u16;

pub const TaskRuntime = struct {
    ptr: *anyopaque,
    process_id: ?ProcessId = null,
    vtable: *const VTable,

    pub const SpawnError = error{ConcurrencyUnavailable};
    pub const DriveError = error{
        Deadlock,
        SchedulerFailed,
    };
    pub const BlockError = error{
        Canceled,
        SchedulerFailed,
    };

    pub const VTable = struct {
        /// Spawn a cooperative task running `entry(arg)`. Returns a stable
        /// task id usable as a wait-key payload.
        spawn: *const fn (ptr: *anyopaque, process_id: ?ProcessId, entry: *const fn (*anyopaque) void, arg: *anyopaque) SpawnError!u64,
        /// Whether the caller is currently running inside a scheduled task
        /// (as opposed to the harness/main context driving the scheduler).
        in_task: *const fn (ptr: *anyopaque) bool,
        /// The stable id of the current scheduled task, or null from the
        /// harness/main context.
        current_task_id: *const fn (ptr: *anyopaque) ?u64,
        /// Park the current task on `key`. Must only be called in-task.
        block: *const fn (ptr: *anyopaque, key: usize) void,
        /// Park on `key` as a cancellation point. Main-context scheduler
        /// failures use `SchedulerFailed`; task cancellation uses `Canceled`.
        block_cancelable: *const fn (ptr: *anyopaque, key: usize) BlockError!void,
        /// Wake up to `max_count` tasks parked on `key`.
        wake: *const fn (ptr: *anyopaque, key: usize, max_count: usize) usize,
        /// Drive the scheduler from the main context until `done.*` is true.
        /// Deterministic deadlock and scheduler failures are latched for the
        /// runner and returned here so ABI bridges can stop cleanly.
        run_until_done: *const fn (ptr: *anyopaque, done: *const bool) DriveError!void,
        /// Arm a cancellation request against `task_id`. Idempotent;
        /// unknown/completed ids are no-ops.
        request_cancel: *const fn (ptr: *anyopaque, task_id: u64) void,
        /// Consume a deliverable cancellation request on the calling task.
        /// Returns true when the caller must surface `error.Canceled`.
        take_cancel_request: *const fn (ptr: *anyopaque) bool,
        /// Whether the calling task acknowledged cancellation without re-arming it.
        cancel_acknowledged: *const fn (ptr: *anyopaque) bool,
        /// Re-arm the cancellation request after a delivered cancellation.
        recancel: *const fn (ptr: *anyopaque) void,
        /// Swap the calling context's cancel-protection state.
        swap_cancel_protection: *const fn (ptr: *anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection,
        /// Stop a runner callback whose awaited result cannot be produced.
        /// Never return fabricated bytes through std.Io's untyped await ABI.
        abort_failed: *const fn (ptr: *anyopaque) noreturn,
    };

    pub fn spawn(self: TaskRuntime, entry: *const fn (*anyopaque) void, arg: *anyopaque) SpawnError!u64 {
        return self.vtable.spawn(self.ptr, self.process_id, entry, arg);
    }

    pub fn inTask(self: TaskRuntime) bool {
        return self.vtable.in_task(self.ptr);
    }

    pub fn currentTaskId(self: TaskRuntime) ?u64 {
        return self.vtable.current_task_id(self.ptr);
    }

    pub fn block(self: TaskRuntime, key: usize) void {
        self.vtable.block(self.ptr, key);
    }

    pub fn blockCancelable(self: TaskRuntime, key: usize) BlockError!void {
        try self.vtable.block_cancelable(self.ptr, key);
    }

    pub fn wake(self: TaskRuntime, key: usize, max_count: usize) usize {
        return self.vtable.wake(self.ptr, key, max_count);
    }

    pub fn runUntilDone(self: TaskRuntime, done: *const bool) DriveError!void {
        try self.vtable.run_until_done(self.ptr, done);
    }

    pub fn abortFailed(self: TaskRuntime) noreturn {
        self.vtable.abort_failed(self.ptr);
    }

    pub fn requestCancel(self: TaskRuntime, task_id: u64) void {
        self.vtable.request_cancel(self.ptr, task_id);
    }

    pub fn takeCancelRequest(self: TaskRuntime) bool {
        return self.vtable.take_cancel_request(self.ptr);
    }

    pub fn cancelAcknowledged(self: TaskRuntime) bool {
        return self.vtable.cancel_acknowledged(self.ptr);
    }

    pub fn recancel(self: TaskRuntime) void {
        self.vtable.recancel(self.ptr);
    }

    pub fn swapCancelProtection(self: TaskRuntime, new: std.Io.CancelProtection) std.Io.CancelProtection {
        return self.vtable.swap_cancel_protection(self.ptr, new);
    }
};

/// Process-level control over scheduler-owned work.
///
/// The I/O backend owns handles and futures; the scheduler owns fibers. This
/// seam lets process kill close both sides without making the backend depend on
/// scheduler internals.
pub const ProcessTaskControl = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        kill_process: *const fn (ptr: *anyopaque, process_id: ProcessId) void,
        task_active: *const fn (ptr: *const anyopaque, task_id: u64) bool,
    };

    pub fn killProcess(self: ProcessTaskControl, process_id: ProcessId) void {
        self.vtable.kill_process(self.ptr, process_id);
    }

    pub fn taskActive(self: ProcessTaskControl, task_id: u64) bool {
        return self.vtable.task_active(self.ptr, task_id);
    }
};

/// Harness-facing control over one simulation's cooperative task scheduler.
///
/// This is separate from `TaskRuntime`: application-facing `std.Io` uses the
/// runtime to spawn and await tasks, while `SimControl` uses this view to
/// inspect or drain the scheduler belonging to that specific simulation.
pub const TaskControl = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const CallbackError = error{ OutOfMemory, SchedulerFailed };

    pub const Failure = union(enum) {
        deadlock,
        /// The simulation's deterministic step budget ran out.
        step_budget_exceeded,
        scheduler_error: []const u8,
        /// `failRun` stopped the run; the payload is the error name.
        task_failed: []const u8,
    };

    pub const VTable = struct {
        run_until_idle: *const fn (ptr: *anyopaque) anyerror!void,
        blocked_count: *const fn (ptr: *const anyopaque) usize,
        failure: *const fn (ptr: *const anyopaque) ?Failure,
        invoke: ?*const fn (ptr: *anyopaque, entry: *const fn (*anyopaque) void, arg: *anyopaque) CallbackError!void = null,
        fail_run: ?*const fn (ptr: *anyopaque, err: anyerror) void = null,
        retarget_deadlines: ?*const fn (ptr: *anyopaque) void = null,
    };

    /// Reproject every timeout armed on a host clock, and move parked waits
    /// to their new deadlines, after a clock jump, suspend, or drift change.
    pub fn retargetDeadlines(self: TaskControl) void {
        if (self.vtable.retarget_deadlines) |retarget| retarget(self.ptr);
    }

    /// Fail the run from the current task or the scenario. The first terminal
    /// failure wins; the scheduler dispatches nothing more, and the runner
    /// reports `task_failed` with the error's name. Return promptly after
    /// calling this.
    pub fn failRun(self: TaskControl, err: anyerror) void {
        if (self.vtable.fail_run) |fail_run| fail_run(self.ptr, err);
    }

    pub fn runUntilIdle(self: TaskControl) !void {
        try self.vtable.run_until_idle(self.ptr);
    }

    pub fn blockedCount(self: TaskControl) usize {
        return self.vtable.blocked_count(self.ptr);
    }

    /// Terminal scheduler failure, if a task-driving bridge had to suppress
    /// it because the corresponding `std.Io` ABI has no error channel.
    pub fn failure(self: TaskControl) ?Failure {
        return self.vtable.failure(self.ptr);
    }

    /// Run a harness callback with a return boundary for terminal scheduler
    /// failures. This is a main-context call, not a scheduled task, so it
    /// consumes no decisions or steps. Aborted callback frames are discarded.
    pub fn invoke(self: TaskControl, entry: *const fn (*anyopaque) void, arg: *anyopaque) CallbackError!void {
        if (self.vtable.invoke) |invoke_callback| return try invoke_callback(self.ptr, entry, arg);
        entry(arg);
    }
};
