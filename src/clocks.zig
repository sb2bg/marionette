//! Independent per-host clocks over one simulated timeline.
//!
//! The scheduler, timers, faults, and traces run on one true simulated time.
//! Each host reads that time through its own clocks:
//!
//! - `awake` starts at the true start time plus the host's offset and runs at
//!   `1 + drift_ppm / 1_000_000` of true time. It never jumps.
//! - `boot` is `awake` plus the time the host spent suspended.
//! - `real` is `boot` plus every wall-clock jump, forward or backward.
//!
//! Without clock options or clock faults no model exists and every clock of
//! every host reads true time, as before 0.12.

const std = @import("std");
const Io = std.Io;

/// `SimulateOptions.clocks`.
pub const Options = struct {
    /// Fixed offset and drift per host, by host index. Hosts past the end use
    /// the seeded ranges below.
    hosts: []const Host = &.{},
    /// Each host without a fixed entry draws an initial offset in
    /// `[-max_offset_ns, max_offset_ns]`.
    max_offset_ns: u64 = 0,
    /// Each host without a fixed entry draws a drift in
    /// `[-max_drift_ppm, max_drift_ppm]`.
    max_drift_ppm: u32 = 0,
    /// Every timer (a sleep, or a wait with a timeout) fires up to this much
    /// late, drawn per timer.
    max_timer_delay_ns: u64 = 0,

    pub fn isDefault(self: Options) bool {
        return self.hosts.len == 0 and self.max_offset_ns == 0 and self.max_drift_ppm == 0 and
            self.max_timer_delay_ns == 0;
    }

    pub fn validate(self: Options, host_count: usize) error{InvalidClockOptions}!void {
        if (self.hosts.len > host_count) return error.InvalidClockOptions;
        if (self.max_drift_ppm > max_drift_ppm) return error.InvalidClockOptions;
        if (self.max_offset_ns > std.math.maxInt(i64)) return error.InvalidClockOptions;
        for (self.hosts) |host| try validateDrift(host.drift_ppm);
    }
};

/// One host's fixed clock settings.
pub const Host = struct {
    offset_ns: i64 = 0,
    drift_ppm: i32 = 0,
};

/// Drift is bounded so every clock keeps moving forward.
pub const max_drift_ppm: u32 = 500_000;

pub fn validateDrift(ppm: i32) error{InvalidClockOptions}!void {
    if (@abs(ppm) > max_drift_ppm) return error.InvalidClockOptions;
}

pub const ppm_scale: i128 = 1_000_000;

/// The clock a timeout is measured on. A relative timeout on the real clock
/// measures elapsed time, which a wall-clock jump does not change.
pub fn baseClock(timeout: Io.Timeout) Io.Clock {
    return switch (timeout) {
        .none => .awake,
        .duration => |duration| if (duration.clock == .real) .boot else duration.clock,
        .deadline => |deadline| deadline.clock,
    };
}

/// A timeout armed on one host's clock. Its true time moves when a clock
/// fault changes when that clock reaches the target, until it has passed.
/// Armed deadlines are registered with the world, so they must stay at one
/// address until disarmed.
pub const Deadline = struct {
    host: usize,
    base: Io.Clock,
    /// The base clock reading the timeout waits for.
    target: i128,
    /// The true time the base clock reaches `target`, as last projected.
    /// Fixed once it has passed.
    /// Null while the target lies beyond the representable timeline.
    due: ?u64,
    /// Timer delay after `due`.
    delay: u64 = 0,
    /// The scheduler task whose stack holds this deadline; null for the
    /// main context. A killed task's stack is discarded without unwinding,
    /// so the scheduler disarms its deadlines when it retires it.
    task: ?u64 = null,
    next: ?*Deadline = null,
    prev: ?*Deadline = null,

    /// The true time the timeout fires.
    pub fn trueNs(self: *const Deadline) ?u64 {
        return std.math.add(u64, self.due orelse return null, self.delay) catch null;
    }

    pub fn expired(self: *const Deadline, now: u64) bool {
        return (self.trueNs() orelse return false) <= now;
    }

    /// Reproject `due` after a clock fault at `now`.
    pub fn refresh(self: *Deadline, model: *const Model, now: u64) void {
        if (self.due) |due| if (due <= now) return;
        self.due = model.hosts[self.host].trueTimeAt(self.base, self.target, now);
    }
};

/// Every armed deadline, so a clock fault can reproject them.
pub const DeadlineList = struct {
    head: ?*Deadline = null,

    pub fn arm(self: *DeadlineList, deadline: *Deadline) void {
        deadline.prev = null;
        deadline.next = self.head;
        if (self.head) |head| head.prev = deadline;
        self.head = deadline;
    }

    pub fn disarm(self: *DeadlineList, deadline: *Deadline) void {
        if (deadline.prev) |prev| prev.next = deadline.next else self.head = deadline.next;
        if (deadline.next) |next| next.prev = deadline.prev;
        deadline.next = null;
        deadline.prev = null;
    }

    /// Disarm every deadline on `task`'s stack.
    pub fn disarmTask(self: *DeadlineList, task: u64) void {
        var cursor = self.head;
        while (cursor) |deadline| {
            cursor = deadline.next;
            if (deadline.task == task) self.disarm(deadline);
        }
    }

    pub fn refresh(self: *DeadlineList, model: *const Model, now: u64) void {
        var cursor = self.head;
        while (cursor) |deadline| : (cursor = deadline.next) deadline.refresh(model, now);
    }
};

pub const Model = struct {
    hosts: []State,
    max_timer_delay_ns: u64,

    pub const State = struct {
        /// True time of the last drift change.
        anchor_true: u64,
        /// Awake time in millionths of a nanosecond. Carry the fractional
        /// part across rate changes, rounding only when reading the clock.
        anchor_scaled: i128,
        drift_ppm: i32,
        /// Time spent suspended.
        suspended: i128 = 0,
        /// Net wall-clock jumps.
        jumped: i128 = 0,

        fn scaled(self: State, true_ns: u64) i128 {
            const elapsed: i128 = true_ns -| self.anchor_true;
            return self.anchor_scaled + elapsed * (ppm_scale + self.drift_ppm);
        }

        fn awake(self: State, true_ns: u64) i128 {
            return @divFloor(self.scaled(true_ns), ppm_scale);
        }

        fn extra(self: State, clock: Io.Clock) i128 {
            return switch (clock) {
                .awake => 0,
                .boot => self.suspended,
                .real => self.suspended + self.jumped,
                .cpu_process, .cpu_thread => unreachable,
            };
        }

        pub fn read(self: State, clock: Io.Clock, true_ns: u64) i128 {
            return self.awake(true_ns) + self.extra(clock);
        }

        /// The earliest true time, at least `now`, at which `clock` reads
        /// at least `target`, or null if that time is beyond the timeline.
        pub fn trueTimeAt(self: State, clock: Io.Clock, target: i128, now: u64) ?u64 {
            const awake_target = target - self.extra(clock);
            if (awake_target <= self.awake(now)) return now;
            const rate = ppm_scale + self.drift_ppm;
            const needed = awake_target * ppm_scale - self.anchor_scaled;
            const elapsed = @divFloor(needed + rate - 1, rate);
            const at = @as(i128, self.anchor_true) + elapsed;
            return std.math.cast(u64, at);
        }

        pub fn setDrift(self: *State, ppm: i32, now: u64) void {
            self.anchor_scaled = self.scaled(now);
            self.anchor_true = now;
            self.drift_ppm = ppm;
        }
    };

    pub fn deinit(self: *Model, allocator: std.mem.Allocator) void {
        allocator.free(self.hosts);
        self.* = undefined;
    }
};
