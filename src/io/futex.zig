//! Cooperative futex wait-set handle and `std.Io` futex operations.

const std = @import("std");
const clocks_module = @import("../clocks.zig");
const Io = std.Io;

const wait_key_tag_bits = 3;

pub const WaitKeyError = error{WaitKeyPayloadOutOfRange};

pub const WaitKeyTag = enum(usize) {
    futex = 0,
    listener = 1,
    connection = 2,
    sleep = 3,
    /// Async task completion, keyed by scheduler task id.
    task = 4,
    /// Simulated disk operation completion deadline.
    disk = 5,
    /// `Io.Group` completion, keyed by backend-local group id.
    group = 6,
    /// Advisory file-lock availability, keyed by registry-local lock id.
    file_lock = 7,
};

pub const FutexWaitResult = enum {
    woken,
    timed_out,
    /// The wait was interrupted by a consumed cancellation request. Only
    /// cancelable waits resume with this result.
    canceled,
    /// The scheduler latched a terminal failure while the main context drove
    /// this wait. Task-side waits never produce this result.
    failed,
};

pub const FutexWaitSet = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        block: *const fn (ptr: *anyopaque, key: usize) void,
        block_until: *const fn (ptr: *anyopaque, key: usize, deadline_ns: ?u64) FutexWaitResult,
        /// Park as a cancellation point: an armed cancellation request is
        /// consumed and delivered as `.canceled`, either at entry or by
        /// interrupting the wait.
        block_until_cancelable: *const fn (ptr: *anyopaque, key: usize, deadline_ns: ?u64) FutexWaitResult,
        /// Park until woken or a host-clock deadline passes; a clock fault
        /// reprojects the deadline while parked.
        block_until_deadline: *const fn (ptr: *anyopaque, key: usize, deadline: *const clocks_module.Deadline, cancelable: bool) FutexWaitResult,
        wake: *const fn (ptr: *anyopaque, key: usize, max_count: usize) usize,
    };

    pub fn block(self: FutexWaitSet, key: usize) void {
        self.vtable.block(self.ptr, key);
    }

    pub fn blockUntil(self: FutexWaitSet, key: usize, deadline_ns: ?u64) FutexWaitResult {
        return self.vtable.block_until(self.ptr, key, deadline_ns);
    }

    pub fn blockUntilCancelable(self: FutexWaitSet, key: usize, deadline_ns: ?u64) FutexWaitResult {
        return self.vtable.block_until_cancelable(self.ptr, key, deadline_ns);
    }

    /// `blockUntil` or `blockUntilCancelable` on an armed host-clock
    /// deadline, or with none.
    pub fn blockUntilDeadline(self: FutexWaitSet, key: usize, deadline: ?*const clocks_module.Deadline, cancelable: bool) FutexWaitResult {
        const armed = deadline orelse return if (cancelable) self.blockUntilCancelable(key, null) else self.blockUntil(key, null);
        return self.vtable.block_until_deadline(self.ptr, key, armed, cancelable);
    }

    pub fn wake(self: FutexWaitSet, key: usize, max_count: usize) usize {
        return self.vtable.wake(self.ptr, key, max_count);
    }
};

pub const max_wait_key_payload = std.math.maxInt(usize) >> wait_key_tag_bits;

pub fn waitKeyChecked(comptime tag: WaitKeyTag, id: usize) WaitKeyError!usize {
    if (id > max_wait_key_payload) return error.WaitKeyPayloadOutOfRange;
    return (id << wait_key_tag_bits) | @backingInt(tag);
}

pub fn waitKey(comptime tag: WaitKeyTag, id: usize) usize {
    return waitKeyChecked(tag, id) catch std.debug.panic(
        "wait-key payload {} for tag {s} exceeds maximum {}",
        .{ id, @tagName(tag), max_wait_key_payload },
    );
}

/// Sleep-tagged task-start waits use the even payloads from 2 up, disjoint
/// from the plain sleep key (payload 0).
pub fn taskStartWaitKeyChecked(task_id: u64) WaitKeyError!usize {
    const narrowed = std.math.cast(usize, task_id) orelse
        return error.WaitKeyPayloadOutOfRange;
    const doubled = std.math.mul(usize, narrowed, 2) catch
        return error.WaitKeyPayloadOutOfRange;
    const payload = std.math.add(usize, doubled, 2) catch
        return error.WaitKeyPayloadOutOfRange;
    return waitKeyChecked(.sleep, payload);
}

pub fn taskStartWaitKey(task_id: u64) usize {
    return taskStartWaitKeyChecked(task_id) catch std.debug.panic(
        "task id {} exceeds tagged wait-key capacity",
        .{task_id},
    );
}

test "tagged wait keys preserve the maximum payload and reject the first invalid payload" {
    try std.testing.expectEqual(
        std.math.maxInt(usize),
        try waitKeyChecked(.file_lock, max_wait_key_payload),
    );
    try std.testing.expectError(
        error.WaitKeyPayloadOutOfRange,
        waitKeyChecked(.file_lock, max_wait_key_payload + 1),
    );
}

test "task-start wait keys are bounded and miss the plain sleep key" {
    const max_task_id: u64 = @intCast((max_wait_key_payload - 2) / 2);

    _ = try taskStartWaitKeyChecked(max_task_id);
    try std.testing.expect(taskStartWaitKey(0) != waitKey(.sleep, 0));
    try std.testing.expectError(
        error.WaitKeyPayloadOutOfRange,
        taskStartWaitKeyChecked(max_task_id + 1),
    );
}

pub fn Ops(comptime Backend: type) type {
    return struct {
        fn backendFromUserdata(userdata: ?*anyopaque) *Backend {
            return @ptrCast(@alignCast(userdata.?));
        }

        fn supportsClock(clock: Io.Clock) bool {
            return switch (clock) {
                .real, .awake, .boot => true,
                .cpu_process, .cpu_thread => false,
            };
        }

        pub fn simFutexWait(
            userdata: ?*anyopaque,
            ptr: *const u32,
            expected: u32,
            timeout: Io.Timeout,
        ) Io.Cancelable!void {
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return error.Canceled;
            // A cancellation point delivers an armed request even when the
            // wait would otherwise complete without parking.
            if (backend.task_runtime) |runtime| {
                if (runtime.takeCancelRequest()) return error.Canceled;
            }
            if (@atomicLoad(u32, ptr, .monotonic) != expected) return;
            var armed: clocks_module.Deadline = undefined;
            const deadline: ?*clocks_module.Deadline = if (simFutexDeadline(backend, timeout)) |single_clock_ns| blk: {
                backend.armDeadline(&armed, timeout, single_clock_ns);
                break :blk &armed;
            } else null;
            defer if (deadline) |active| backend.disarmDeadline(active);
            if (deadline) |active| if (active.trueNs() <= backend.world.now()) return;

            // Cooperative atomicity: no task can run between this value check
            // and the park unless this function yields.
            const wait_set = backend.futex_wait_set orelse @panic("sim futex wait requires an attached scheduler");
            const key = backend.beginFutexWait(ptr);
            defer backend.endFutexWait(ptr);
            switch (wait_set.blockUntilDeadline(key, deadline, true)) {
                .woken => {},
                .timed_out => {},
                .canceled => return error.Canceled,
                .failed => return error.Canceled,
            }
        }

        fn simFutexDeadline(backend: *Backend, timeout: Io.Timeout) ?u64 {
            if (timeout != .none and !supportsClock(clocks_module.baseClock(timeout))) return null;
            return switch (timeout) {
                .none => null,
                .duration => |duration| {
                    if (!supportsClock(duration.clock)) return null;
                    if (duration.raw.nanoseconds <= 0) return backend.world.now();

                    const now = backend.world.now();
                    const delta: u64 = std.math.cast(u64, duration.raw.nanoseconds) orelse return null;
                    if (std.math.maxInt(u64) - now < delta) return null;
                    return now + delta;
                },
                .deadline => |deadline| {
                    if (!supportsClock(deadline.clock)) return null;
                    return std.math.cast(u64, deadline.raw.nanoseconds) orelse backend.world.now();
                },
            };
        }

        pub fn simFutexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return;
            if (@atomicLoad(u32, ptr, .monotonic) != expected) return;

            const wait_set = backend.futex_wait_set orelse @panic("sim futex wait requires an attached scheduler");
            const key = backend.beginFutexWait(ptr);
            defer backend.endFutexWait(ptr);
            switch (wait_set.blockUntil(key, null)) {
                .woken => {},
                .timed_out => {},
                .canceled => unreachable,
                .failed => return,
            }
        }

        pub fn simFutexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
            if (max_waiters == 0) return;
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return;
            const wait_set = backend.futex_wait_set orelse return;
            const key = backend.futexWakeKey(ptr) orelse return;
            _ = wait_set.wake(key, max_waiters);
        }
    };
}

/// Decode the one modeled wait dependency with a unique owner: task completion.
pub fn taskWaitTarget(key: usize) ?u64 {
    if (key & ((1 << wait_key_tag_bits) - 1) != @backingInt(WaitKeyTag.task)) return null;
    return key >> wait_key_tag_bits;
}
