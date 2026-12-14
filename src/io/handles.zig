//! A simulated file, directory, pipe or socket has a positive numeric ID.
//! std.Io exposes all four as fd_t, which is an opaque pointer on Windows.
//! These tokens never refer to memory and must never reach a native syscall.
const std = @import("std");
const Handle = std.Io.File.Handle;

pub fn id(handle: Handle) usize {
    return if (@typeInfo(Handle) == .pointer) @intFromPtr(handle) else @intCast(handle);
}

pub fn fromId(value: u64) Handle {
    return if (@typeInfo(Handle) == .pointer) @ptrFromInt(@as(usize, @intCast(value))) else @intCast(value);
}

test "simulated handle identities survive std.Io and wait-key conversions" {
    for ([_]u64{ 1000, 1001, std.math.maxInt(i32) }) |value| {
        const file: std.Io.File.Handle = fromId(value);
        const dir: std.Io.Dir.Handle = file;
        const socket: std.Io.net.Socket.Handle = dir;
        try std.testing.expectEqual(value, id(socket));
    }
}
