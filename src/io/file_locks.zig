//! Storage-domain coordination for file identities, path mutations and
//! shared positions. Waiting tasks can outlive the backend that owned a lock.
const std = @import("std");
const Io = std.Io;
const FileIo = @import("../disk/root.zig").SimDisk.FileIo;
const futex_module = @import("futex.zig");
const TaskRuntime = @import("task.zig").TaskRuntime;
const ProcessTaskControl = @import("task.zig").ProcessTaskControl;

pub const FileLockRegistry = struct {
    allocator: std.mem.Allocator,
    locks: std.ArrayList(LockState) = .empty,
    next_key: usize = 1,

    const LockState = struct {
        file_index: usize,
        key: usize,
        shared: usize = 0,
        exclusive: bool = false,
        reservations: usize = 0,
        waiters: std.ArrayList(*Waiter) = .empty,

        fn deinit(self: *LockState, allocator: std.mem.Allocator) void {
            for (self.waiters.items) |waiter| waiter.abandon(allocator);
            self.waiters.deinit(allocator);
            self.* = undefined;
        }
    };

    const Waiter = struct {
        owner: *anyopaque,
        task_owned: bool,
        ready: bool = false,
        aborted: bool = false,
        /// An open in progress owns a reference before it has a handle.
        /// A lock change on an existing handle needs no extra reference.
        opening: ?FileIo,

        // Only for discarded stacks. Normally openFileHandle transfers the
        // reference to the handle or releases it on error (including cancel).
        fn abandon(self: *Waiter, allocator: std.mem.Allocator) void {
            if (self.opening) |file| file.release();
            allocator.destroy(self);
        }
    };

    pub fn init(allocator: std.mem.Allocator) FileLockRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FileLockRegistry) void {
        for (self.locks.items) |*lock| lock.deinit(self.allocator);
        self.locks.deinit(self.allocator);
        self.* = undefined;
    }

    fn find(self: *FileLockRegistry, file_index: usize) ?*LockState {
        const index = self.findIndex(file_index) orelse return null;
        return &self.locks.items[index];
    }

    fn findIndex(self: *FileLockRegistry, file_index: usize) ?usize {
        for (self.locks.items, 0..) |*lock, index| {
            if (lock.file_index == file_index) {
                return index;
            }
        }
        return null;
    }

    fn getOrCreate(self: *FileLockRegistry, file_index: usize) std.mem.Allocator.Error!*LockState {
        if (self.find(file_index)) |lock| return lock;
        const key = self.next_key;
        self.next_key += 1;
        try self.locks.append(self.allocator, .{
            .file_index = file_index,
            .key = key,
        });
        return &self.locks.items[self.locks.items.len - 1];
    }

    pub fn acquire(
        self: *FileLockRegistry,
        owner: *anyopaque,
        runtime: ?TaskRuntime,
        file_index: usize,
        lock_mode: Io.File.Lock,
        nonblocking: bool,
        opening: ?FileIo,
    ) (std.mem.Allocator.Error || error{ WouldBlock, Canceled })!void {
        if (lock_mode == .none) return;

        while (true) {
            const lock = try self.getOrCreate(file_index);
            const available = switch (lock_mode) {
                .none => true,
                .shared => lock.reservations == 0 and !lock.exclusive,
                .exclusive => lock.reservations == 0 and !lock.exclusive and lock.shared == 0,
            };
            if (available) {
                switch (lock_mode) {
                    .none => {},
                    .shared => lock.shared += 1,
                    .exclusive => lock.exclusive = true,
                }
                return;
            }
            if (nonblocking) return error.WouldBlock;

            const task_runtime = runtime orelse return error.WouldBlock;
            const in_task = task_runtime.inTask();
            const waiter = try self.allocator.create(Waiter);
            var waiter_owned = true;
            errdefer if (waiter_owned) self.allocator.destroy(waiter);
            waiter.* = .{
                .owner = owner,
                .task_owned = in_task,
                .opening = opening,
            };
            try lock.waiters.append(self.allocator, waiter);
            waiter_owned = false;
            const key = lock.key;
            if (in_task) {
                task_runtime.blockCancelable(futex_module.waitKey(.file_lock, key)) catch |err| switch (err) {
                    error.Canceled, error.SchedulerFailed => {
                        self.removeWaiter(waiter);
                        return error.Canceled;
                    },
                };
            } else {
                task_runtime.runUntilDone(&waiter.ready) catch {
                    self.removeWaiter(waiter);
                    return error.Canceled;
                };
            }
            const aborted = waiter.aborted;
            self.removeWaiter(waiter);
            if (aborted) return error.Canceled;
        }
    }

    pub fn release(
        self: *FileLockRegistry,
        runtime: ?TaskRuntime,
        file_index: usize,
        lock_mode: Io.File.Lock,
    ) void {
        if (lock_mode == .none) return;
        const lock = self.find(file_index) orelse unreachable;
        switch (lock_mode) {
            .none => {},
            .shared => {
                std.debug.assert(lock.shared > 0);
                lock.shared -= 1;
            },
            .exclusive => {
                std.debug.assert(lock.exclusive);
                lock.exclusive = false;
            },
        }
        for (lock.waiters.items) |waiter| waiter.ready = true;
        const key = lock.key;
        const empty = lock.shared == 0 and !lock.exclusive and lock.reservations == 0 and lock.waiters.items.len == 0;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(
                futex_module.waitKey(.file_lock, key),
                std.math.maxInt(usize),
            );
        }
        if (empty) {
            const index = self.findIndex(file_index) orelse unreachable;
            var removed = self.locks.orderedRemove(index);
            removed.deinit(self.allocator);
        }
    }

    pub fn reserveIdentity(
        self: *FileLockRegistry,
        file_index: usize,
    ) (std.mem.Allocator.Error || error{WouldBlock})!void {
        const lock = try self.getOrCreate(file_index);
        if (lock.shared != 0 or lock.exclusive or lock.reservations != 0) return error.WouldBlock;
        lock.reservations += 1;
    }

    pub fn releaseIdentityReservation(
        self: *FileLockRegistry,
        runtime: ?TaskRuntime,
        file_index: usize,
    ) void {
        const lock = self.find(file_index) orelse unreachable;
        std.debug.assert(lock.reservations > 0);
        lock.reservations -= 1;
        for (lock.waiters.items) |waiter| waiter.ready = true;
        const key = lock.key;
        const empty = lock.shared == 0 and !lock.exclusive and lock.reservations == 0 and lock.waiters.items.len == 0;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(
                futex_module.waitKey(.file_lock, key),
                std.math.maxInt(usize),
            );
        }
        if (empty) {
            const index = self.findIndex(file_index) orelse unreachable;
            var removed = self.locks.orderedRemove(index);
            removed.deinit(self.allocator);
        }
    }

    /// Turn a held exclusive lock into a shared one without releasing it.
    pub fn downgrade(self: *FileLockRegistry, runtime: ?TaskRuntime, file_index: usize) void {
        const lock = self.find(file_index) orelse unreachable;
        std.debug.assert(lock.exclusive);
        lock.exclusive = false;
        lock.shared += 1;
        for (lock.waiters.items) |waiter| waiter.ready = true;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(futex_module.waitKey(.file_lock, lock.key), std.math.maxInt(usize));
        }
    }

    fn removeWaiter(self: *FileLockRegistry, waiter: *Waiter) void {
        for (self.locks.items, 0..) |*lock, lock_index| {
            for (lock.waiters.items, 0..) |candidate, waiter_index| {
                if (candidate != waiter) continue;
                _ = lock.waiters.swapRemove(waiter_index);
                self.allocator.destroy(waiter);
                self.removeLockIfEmpty(lock_index);
                return;
            }
        }
        unreachable;
    }

    fn removeLockIfEmpty(self: *FileLockRegistry, index: usize) void {
        const lock = &self.locks.items[index];
        if (lock.shared != 0 or lock.exclusive or lock.reservations != 0 or lock.waiters.items.len != 0) {
            return;
        }
        var removed = self.locks.orderedRemove(index);
        removed.deinit(self.allocator);
    }

    pub fn retireWaiters(self: *FileLockRegistry, owner: *anyopaque) void {
        var lock_index = self.locks.items.len;
        while (lock_index > 0) {
            lock_index -= 1;
            const lock = &self.locks.items[lock_index];
            var index: usize = 0;
            while (index < lock.waiters.items.len) {
                const waiter = lock.waiters.items[index];
                if (waiter.owner != owner) {
                    index += 1;
                    continue;
                }
                if (!waiter.task_owned) {
                    waiter.aborted = true;
                    waiter.ready = true;
                    index += 1;
                    continue;
                }
                _ = lock.waiters.swapRemove(index);
                waiter.abandon(self.allocator);
            }
            self.removeLockIfEmpty(lock_index);
        }
    }
};

/// Coordinates pathname users with rename/delete without serializing
/// operations on unrelated files. States are separately allocated so a task
/// may safely park while the index grows.
pub const PathGate = struct {
    allocator: std.mem.Allocator,
    states: std.ArrayList(*State) = .empty,
    next_key: usize = 1,
    /// Names each open file description's position lock.
    next_open_id: u64 = 0,

    const key_base = @as(usize, 1) << (@bitSizeOf(usize) - 5);

    const Owner = struct {
        backend: *anyopaque,
        task_id: ?u64,

        fn eql(a: Owner, b: Owner) bool {
            return a.backend == b.backend and a.task_id == b.task_id;
        }
    };

    const Waiter = struct {
        owner: *anyopaque,
        task_owned: bool,
        ready: bool = false,
        aborted: bool = false,
    };

    const Error = std.mem.Allocator.Error || error{ ProcessKilled, Canceled };

    const State = struct {
        path: []u8,
        key: usize,
        active: std.ArrayList(Owner) = .empty,
        reservation: ?Owner = null,
        /// A mutex beside the lease set: one data writer per path, or one
        /// position user per open file description. Leases do not wait on it.
        exclusive: ?Owner = null,
        waiters: std.ArrayList(*Waiter) = .empty,

        fn deinit(state: *State, allocator: std.mem.Allocator) void {
            allocator.free(state.path);
            state.active.deinit(allocator);
            for (state.waiters.items) |waiter| allocator.destroy(waiter);
            state.waiters.deinit(allocator);
            allocator.destroy(state);
        }
    };

    pub fn init(allocator: std.mem.Allocator) PathGate {
        return .{ .allocator = allocator };
    }

    pub fn deinit(gate: *PathGate) void {
        for (gate.states.items) |state| state.deinit(gate.allocator);
        gate.states.deinit(gate.allocator);
        gate.* = undefined;
    }

    fn find(gate: *PathGate, path: []const u8) ?*State {
        for (gate.states.items) |state| {
            if (std.mem.eql(u8, state.path, path)) return state;
        }
        return null;
    }

    fn getOrCreate(gate: *PathGate, path: []const u8) std.mem.Allocator.Error!*State {
        if (gate.find(path)) |state| return state;
        const state = try gate.allocator.create(State);
        errdefer gate.allocator.destroy(state);
        const owned_path = try gate.allocator.dupe(u8, path);
        errdefer gate.allocator.free(owned_path);
        state.* = .{
            .path = owned_path,
            .key = key_base + gate.next_key,
        };
        gate.next_key += 1;
        try gate.states.append(gate.allocator, state);
        return state;
    }

    fn owner(backend: *anyopaque, runtime: ?TaskRuntime) Owner {
        return .{
            .backend = backend,
            .task_id = if (runtime) |task_runtime| task_runtime.currentTaskId() else null,
        };
    }

    fn wait(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, state: *State) Error!void {
        const task_runtime = runtime orelse @panic("pathname contention requires an attached task runtime");
        const waiter = try gate.allocator.create(Waiter);
        var waiter_owned = true;
        errdefer if (waiter_owned) gate.allocator.destroy(waiter);
        waiter.* = .{
            .owner = backend,
            .task_owned = task_runtime.inTask(),
        };
        try state.waiters.append(gate.allocator, waiter);
        waiter_owned = false;
        if (waiter.task_owned) {
            task_runtime.blockCancelable(futex_module.waitKey(.file_lock, state.key)) catch |err| switch (err) {
                error.Canceled, error.SchedulerFailed => {
                    gate.removeWaiter(waiter);
                    return error.Canceled;
                },
            };
        } else {
            task_runtime.runUntilDone(&waiter.ready) catch {
                gate.removeWaiter(waiter);
                return error.Canceled;
            };
        }
        const aborted = waiter.aborted;
        gate.removeWaiter(waiter);
        if (aborted) return error.ProcessKilled;
    }

    pub fn acquire(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, path: []const u8) Error!void {
        const lease_owner = owner(backend, runtime);
        while (true) {
            const state = try gate.getOrCreate(path);
            errdefer gate.removeIfEmpty(state);
            if (state.reservation == null) {
                try state.active.append(gate.allocator, lease_owner);
                return;
            }
            try gate.wait(backend, runtime, state);
        }
    }

    pub fn release(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, path: []const u8) void {
        const state = gate.find(path) orelse unreachable;
        const lease_owner = owner(backend, runtime);
        for (state.active.items, 0..) |candidate, index| {
            if (!candidate.eql(lease_owner)) continue;
            _ = state.active.swapRemove(index);
            gate.wake(runtime, state);
            gate.removeIfEmpty(state);
            return;
        }
        unreachable;
    }

    pub fn lockExclusive(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, name: []const u8) Error!void {
        const lock_owner = owner(backend, runtime);
        while (true) {
            const state = try gate.getOrCreate(name);
            errdefer gate.removeIfEmpty(state);
            if (state.exclusive == null) {
                state.exclusive = lock_owner;
                return;
            }
            try gate.wait(backend, runtime, state);
        }
    }

    pub fn unlockExclusive(gate: *PathGate, runtime: ?TaskRuntime, name: []const u8) void {
        const state = gate.find(name) orelse unreachable;
        state.exclusive = null;
        // Every waiter registers before it blocks. Waking none would record
        // an empty wake, so an uncontended lock leaves no trace.
        if (state.waiters.items.len != 0) gate.wake(runtime, state);
        gate.removeIfEmpty(state);
    }

    pub fn reserve(gate: *PathGate, backend: *anyopaque, runtime: ?TaskRuntime, first_path: []const u8, second_path: ?[]const u8) Error!void {
        const reservation_owner = owner(backend, runtime);
        var reserved = false;
        errdefer if (reserved) gate.releaseReservation(runtime, first_path, second_path);
        while (true) {
            const first = try gate.getOrCreate(first_path);
            errdefer gate.removeIfEmpty(first);
            const second = if (second_path) |path|
                if (std.mem.eql(u8, first_path, path)) first else try gate.getOrCreate(path)
            else
                null;
            errdefer if (second) |state| if (state != first) gate.removeIfEmpty(state);
            const blocked = if (first.reservation != null)
                first
            else if (second) |state|
                if (state.reservation != null) state else null
            else
                null;
            if (blocked) |state| {
                try gate.wait(backend, runtime, state);
                continue;
            }
            first.reservation = reservation_owner;
            if (second) |state| state.reservation = reservation_owner;
            reserved = true;
            while (first.active.items.len != 0 or if (second) |state| state.active.items.len != 0 else false) {
                const state = if (first.active.items.len != 0) first else second.?;
                try gate.wait(backend, runtime, state);
            }
            return;
        }
    }

    pub fn releaseReservation(gate: *PathGate, runtime: ?TaskRuntime, first_path: []const u8, second_path: ?[]const u8) void {
        const first = gate.find(first_path) orelse unreachable;
        first.reservation = null;
        gate.wake(runtime, first);
        if (second_path) |path| if (!std.mem.eql(u8, first_path, path)) {
            const second = gate.find(path) orelse unreachable;
            second.reservation = null;
            gate.wake(runtime, second);
            gate.removeIfEmpty(second);
        };
        gate.removeIfEmpty(first);
    }

    fn wake(_: *PathGate, runtime: ?TaskRuntime, state: *State) void {
        for (state.waiters.items) |waiter| waiter.ready = true;
        if (runtime) |task_runtime| {
            _ = task_runtime.wake(futex_module.waitKey(.file_lock, state.key), std.math.maxInt(usize));
        }
    }

    fn removeWaiter(gate: *PathGate, waiter: *Waiter) void {
        for (gate.states.items) |state| {
            for (state.waiters.items, 0..) |candidate, index| {
                if (candidate != waiter) continue;
                _ = state.waiters.swapRemove(index);
                gate.allocator.destroy(waiter);
                gate.removeIfEmpty(state);
                return;
            }
        }
        unreachable;
    }

    fn removeIfEmpty(gate: *PathGate, state: *State) void {
        if (state.active.items.len != 0 or state.reservation != null or state.exclusive != null or state.waiters.items.len != 0) return;
        for (gate.states.items, 0..) |candidate, index| {
            if (candidate != state) continue;
            _ = gate.states.swapRemove(index);
            state.deinit(gate.allocator);
            return;
        }
        unreachable;
    }

    pub fn retireInactive(gate: *PathGate, backend: *anyopaque, control: ?ProcessTaskControl, runtime: ?TaskRuntime) void {
        const task_control = control orelse return;
        var state_index: usize = 0;
        while (state_index < gate.states.items.len) {
            const state = gate.states.items[state_index];
            var changed = false;
            var active_index: usize = 0;
            while (active_index < state.active.items.len) {
                const lease_owner = state.active.items[active_index];
                if (lease_owner.backend != backend or lease_owner.task_id == null or task_control.taskActive(lease_owner.task_id.?)) {
                    active_index += 1;
                    continue;
                }
                _ = state.active.swapRemove(active_index);
                changed = true;
            }
            if (state.reservation) |reservation_owner| {
                if (reservation_owner.backend == backend and reservation_owner.task_id != null and !task_control.taskActive(reservation_owner.task_id.?)) {
                    state.reservation = null;
                    changed = true;
                }
            }
            if (state.exclusive) |exclusive_owner| {
                if (exclusive_owner.backend == backend and exclusive_owner.task_id != null and !task_control.taskActive(exclusive_owner.task_id.?)) {
                    state.exclusive = null;
                    changed = true;
                }
            }
            var waiter_index: usize = 0;
            while (waiter_index < state.waiters.items.len) {
                const waiter = state.waiters.items[waiter_index];
                if (waiter.owner != backend) {
                    waiter_index += 1;
                    continue;
                }
                if (!waiter.task_owned) {
                    waiter.aborted = true;
                    changed = true;
                    waiter_index += 1;
                    continue;
                }
                _ = state.waiters.swapRemove(waiter_index);
                gate.allocator.destroy(waiter);
                changed = true;
            }
            if (changed) gate.wake(runtime, state);
            if (state.active.items.len == 0 and state.reservation == null and state.exclusive == null and state.waiters.items.len == 0) {
                _ = gate.states.swapRemove(state_index);
                state.deinit(gate.allocator);
            } else {
                state_index += 1;
            }
        }
    }
};
