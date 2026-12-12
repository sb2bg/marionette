//! Scatter/splat writes shared by simulated stream buffers and batch polls.
const std = @import("std");

/// Bounded streams can take a prefix even when the conceptual repeated
/// payload exceeds usize. Never wrap that request to a short or empty one.
pub fn length(header: []const u8, data: []const []const u8, splat: usize) usize {
    if (data.len == 0) return header.len;
    var total = header.len;
    for (data[0 .. data.len - 1]) |bytes| total +|= bytes.len;
    return total +| (data[data.len - 1].len *| splat);
}

/// Reserve before publishing any bytes. The caller decides how much fits.
pub fn appendPrefix(
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    count: usize,
) std.mem.Allocator.Error!void {
    // A saturated request on an unbounded sink cannot fit in an
    // addressable allocation. Avoid passing SIZE_MAX to the allocator.
    if (count == std.math.maxInt(usize)) return error.OutOfMemory;
    try list.ensureUnusedCapacity(allocator, count);
    var left = count;
    append(list, header, &left);
    if (data.len != 0) {
        for (data[0 .. data.len - 1]) |bytes| append(list, bytes, &left);
        const pattern = data[data.len - 1];
        var copies: usize = 0;
        while (copies < splat and left > 0) : (copies += 1) append(list, pattern, &left);
    }
    std.debug.assert(left == 0);
}

fn append(list: *std.ArrayList(u8), bytes: []const u8, left: *usize) void {
    const n = @min(bytes.len, left.*);
    list.appendSliceAssumeCapacity(bytes[0..n]);
    left.* -= n;
}
