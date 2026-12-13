//! Finite operation sequences for comparison with a model or a native
//! backend. No scheduler decisions, allocation or host I/O are involved.
const std = @import("std");
const Shard = @import("seed.zig").Shard;

/// Enumerate the Cartesian powers of an ordered list of actions through
/// `max_steps`. Histories are shortest first and then lexicographic in
/// list order. Each position in the list is a distinct choice.
pub fn Histories(comptime Action: type, comptime max_steps: usize) type {
    return struct {
        const Self = @This();

        actions: []const Action,
        options: Options,
        total: u64,
        first_width: u64,
        ordinal: u64 = 0,
        buffer: [max_steps]Action = undefined,

        pub const Options = struct {
            /// Include the empty history by default, to check initial state.
            min_steps: usize = 0,
            /// Disjoint global indices for independent workers.
            shard: Shard = .{},
            /// Run just this global index, irrespective of shard ownership.
            rerun: ?u64 = null,
        };

        pub const Case = struct {
            /// Zero-based global index before sharding.
            index: u64,
            /// Borrowed until the next call to next() or at() on the iterator.
            steps: []const Action,
        };

        /// Keep `actions` valid and unchanged throughout iteration. The count
        /// is checked up front so a partial search cannot look exhaustive.
        pub fn init(actions: []const Action, options: Options) !Self {
            if (actions.len == 0 or options.min_steps > max_steps) return error.InvalidHistoryBounds;
            try options.shard.validate();
            var total: u64 = 0;
            var first_width: u64 = 1;
            var width: u64 = 1;
            for (0..max_steps + 1) |depth| {
                if (depth != 0) width = std.math.mul(u64, width, actions.len) catch return error.HistoryCountOverflow;
                if (depth < options.min_steps) continue;
                if (depth == options.min_steps) first_width = width;
                total = std.math.add(u64, total, width) catch return error.HistoryCountOverflow;
            }
            if (options.rerun) |index| if (index >= total) return error.InvalidHistoryIndex;
            return .{ .actions = actions, .options = options, .total = total, .first_width = first_width };
        }

        /// Number of cases this iterator was assigned, including already
        /// returned cases. `total` is the size of the unsharded search.
        pub fn count(self: *const Self) u64 {
            if (self.options.rerun != null) return 1;
            return self.options.shard.caseCount(self.total);
        }

        /// Direct access by global index. Does not advance the iterator.
        pub fn at(self: *Self, index: u64) ?Case {
            if (index >= self.total) return null;
            var offset = index;
            var width = self.first_width;
            var depth = self.options.min_steps;
            while (offset >= width) {
                offset -= width;
                depth += 1;
                width *= self.actions.len; // Checked by init.
            }
            var i = depth;
            while (max_steps != 0 and i != 0) {
                i -= 1;
                self.buffer[i] = self.actions[@intCast(offset % self.actions.len)];
                offset /= self.actions.len;
            }
            return .{ .index = index, .steps = self.buffer[0..depth] };
        }

        pub fn next(self: *Self) ?Case {
            if (self.ordinal >= self.count()) return null;
            const index = self.options.rerun orelse self.options.shard.caseIndex(self.total, self.ordinal).?;
            self.ordinal += 1;
            return self.at(index);
        }
    };
}
