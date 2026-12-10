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

const ppm_scale: i128 = 1_000_000;

/// The clock a timeout is measured on. A relative timeout on the real clock
/// measures elapsed time, which a wall-clock jump does not change.
pub fn baseClock(timeout: Io.Timeout) Io.Clock {
    return switch (timeout) {
        .none => .awake,
        .duration => |duration| if (duration.clock == .real) .boot else duration.clock,
        .deadline => |deadline| deadline.clock,
    };
}

pub const Model = struct {
    hosts: []State,
    max_timer_delay_ns: u64,

    pub const State = struct {
        /// True time of the last drift change.
        anchor_true: u64,
        /// `awake` at `anchor_true`.
        anchor_awake: i128,
        drift_ppm: i32,
        /// Time spent suspended.
        suspended: i128 = 0,
        /// Net wall-clock jumps.
        jumped: i128 = 0,

        fn awake(self: State, true_ns: u64) i128 {
            const elapsed: i128 = true_ns -| self.anchor_true;
            return self.anchor_awake + @divFloor(elapsed * (ppm_scale + self.drift_ppm), ppm_scale);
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
        /// at least `target`, saturated to the clock's range.
        pub fn trueTimeAt(self: State, clock: Io.Clock, target: i128, now: u64) u64 {
            const awake_target = target - self.extra(clock);
            if (awake_target <= self.awake(now)) return now;
            const rate = ppm_scale + self.drift_ppm;
            const needed = awake_target - self.anchor_awake;
            const elapsed = @divFloor(needed * ppm_scale + rate - 1, rate);
            const at = @as(i128, self.anchor_true) + elapsed;
            return std.math.cast(u64, at) orelse std.math.maxInt(u64);
        }

        pub fn setDrift(self: *State, ppm: i32, now: u64) void {
            self.anchor_awake = self.awake(now);
            self.anchor_true = now;
            self.drift_ppm = ppm;
        }
    };

    pub fn deinit(self: *Model, allocator: std.mem.Allocator) void {
        allocator.free(self.hosts);
        self.* = undefined;
    }
};
