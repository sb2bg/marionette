//! Compile-time record formats. `record(fmt, args)` splits its format at
//! compile time into literal text and placeholders, rejects literal text that
//! could not form a valid trace payload, and writes `{s}` string arguments
//! with trace escaping, so an ordinary string value cannot break trace syntax.
//! A field whose value is made only of placeholders and formats to nothing is
//! written as `empty_text`.

const std = @import("std");

pub const Segment = struct {
    kind: Kind,
    /// Literal text, or the placeholder's specifier for `.value`.
    text: []const u8,
    /// Argument index for placeholders.
    arg: usize = 0,
    /// On the first of a run of placeholders that forms a field's entire
    /// value, the run's length. If they all format to nothing, the field is
    /// written as `empty_text`.
    group_len: usize = 0,

    pub const Kind = enum { literal, value, escaped };
};

fn isStringType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => pointer.child == u8,
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| array.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

fn argTypes(comptime Args: type) []const type {
    return switch (@typeInfo(Args)) {
        .@"struct" => |info| info.field_types,
        else => @compileError("record arguments must be a tuple, found " ++ @typeName(Args)),
    };
}

/// Parse and validate `fmt` against `Args`. Compile errors name the problem.
pub fn segments(comptime fmt: []const u8, comptime Args: type) []const Segment {
    comptime {
        @setEvalBranchQuota(20_000 + fmt.len * 200);
        const types = argTypes(Args);
        var result: []const Segment = &.{};
        var literal: []const u8 = "";
        // Shape: literal text with each placeholder replaced by `X`, checked
        // against the trace payload grammar below.
        var shape: []const u8 = "";
        var next_arg: usize = 0;
        var index: usize = 0;
        // Placeholder runs that form a whole field value: start index in
        // `result` and length.
        var groups: []const [2]usize = &.{};
        var group_start: ?usize = null;
        var group_len: usize = 0;
        while (index < fmt.len) {
            const char = fmt[index];
            if (char == '{' and index + 1 < fmt.len and fmt[index + 1] == '{') {
                literal = literal ++ "{";
                shape = shape ++ "{";
                index += 2;
                continue;
            }
            if (char == '}' and index + 1 < fmt.len and fmt[index + 1] == '}') {
                literal = literal ++ "}";
                shape = shape ++ "}";
                index += 2;
                continue;
            }
            if (char == '}') @compileError("record format has an unmatched '}': " ++ fmt);
            if (char != '{') {
                literal = literal ++ fmt[index .. index + 1];
                shape = shape ++ fmt[index .. index + 1];
                index += 1;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, fmt, index, '}') orelse
                @compileError("record format has an unmatched '{': " ++ fmt);
            const spec = fmt[index + 1 .. close];
            if (spec.len != 0 and (spec[0] == '[' or std.ascii.isDigit(spec[0])))
                @compileError("record formats take positional placeholders only: " ++ fmt);
            if (next_arg >= types.len) @compileError("record format has more placeholders than arguments: " ++ fmt);
            if (literal.len != 0 and literal[literal.len - 1] == '=') {
                group_start = result.len + 1;
                group_len = 1;
            } else if (literal.len == 0 and group_start != null) {
                group_len += 1;
            } else {
                group_start = null;
            }
            if (literal.len != 0) result = result ++ &[_]Segment{.{ .kind = .literal, .text = literal }};
            literal = "";
            const escaped = std.mem.eql(u8, spec, "s") and isStringType(types[next_arg]);
            result = result ++ &[_]Segment{.{
                .kind = if (escaped) .escaped else .value,
                .text = spec,
                .arg = next_arg,
            }};
            if (close + 1 == fmt.len or fmt[close + 1] == ' ') {
                if (group_start) |start| groups = groups ++ &[_][2]usize{.{ start, group_len }};
                group_start = null;
            }
            shape = shape ++ "X";
            next_arg += 1;
            index = close + 1;
        }
        if (literal.len != 0) result = result ++ &[_]Segment{.{ .kind = .literal, .text = literal }};
        if (next_arg != types.len) @compileError("record format has fewer placeholders than arguments: " ++ fmt);
        validateShape(fmt, shape);
        var marked: [result.len]Segment = result[0..result.len].*;
        for (groups) |group| marked[group[0]].group_len = group[1];
        const final = marked;
        return &final;
    }
}

fn validateShape(comptime fmt: []const u8, comptime shape: []const u8) void {
    comptime {
        if (shape.len == 0) @compileError("record format is empty");
        if (shape[0] == ' ' or shape[shape.len - 1] == ' ')
            @compileError("record format has a leading or trailing space: " ++ fmt);
        var tokens = std.mem.splitScalar(u8, shape, ' ');
        const name = tokens.next().?;
        for (name) |char| switch (char) {
            'a'...'z', '0'...'9', '_', '.' => {},
            'X' => @compileError("record event names must be literal: " ++ fmt),
            else => @compileError("record event name has an invalid character: " ++ fmt),
        };
        while (tokens.next()) |token| {
            if (token.len == 0) @compileError("record format has a doubled space: " ++ fmt);
            const equals = std.mem.indexOfScalar(u8, token, '=') orelse
                @compileError("record field is not key=value: " ++ fmt);
            const key = token[0..equals];
            const value = token[equals + 1 ..];
            if (key.len == 0) @compileError("record field has an empty key: " ++ fmt);
            for (key) |char| switch (char) {
                'a'...'z', '0'...'9', '_' => {},
                'X' => @compileError("record field keys must be literal: " ++ fmt),
                else => @compileError("record field key has an invalid character: " ++ fmt),
            };
            if (value.len == 0) @compileError("record field has an empty value: " ++ fmt);
            for (value) |char| switch (char) {
                // `%` is reserved for escapes and the empty marker.
                '=', '%', '\n', '\r', '\t', '\\' => @compileError("record field value has an invalid literal character: " ++ fmt),
                else => {},
            };
        }
    }
}

const hex = "0123456789ABCDEF";

/// The trace value of an empty string. Escaping writes `%` only as the start
/// of a `%HH` triple, so a lone `%` value cannot come from any other text.
pub const empty_text = "%";
/// `segments` has already checked the literal grammar. Nonempty escaped
/// strings and these unpadded scalar formats cannot introduce an invalid
/// field. Empty strings, custom formatters, characters, and width/alignment
/// formats still need validation of their complete rendered payload.
pub fn payloadKnownValid(comptime fmt: []const u8, args: anytype) bool {
    inline for (comptime segments(fmt, @TypeOf(args))) |part| switch (part.kind) {
        .literal => {},
        .escaped => {
            const bytes: []const u8 = args[part.arg];
            if (bytes.len == 0) return false;
        },
        .value => {
            const safe = comptime switch (@typeInfo(@TypeOf(args[part.arg]))) {
                .int, .comptime_int => std.mem.eql(u8, part.text, "") or std.mem.eql(u8, part.text, "d") or
                    std.mem.eql(u8, part.text, "x") or std.mem.eql(u8, part.text, "X") or
                    std.mem.eql(u8, part.text, "b") or std.mem.eql(u8, part.text, "o"),
                .float, .comptime_float => std.mem.eql(u8, part.text, "") or std.mem.eql(u8, part.text, "d") or std.mem.eql(u8, part.text, "e"),
                .bool => std.mem.eql(u8, part.text, ""),
                else => false,
            };
            if (!safe) return false;
        },
    };
    return true;
}

fn isPlain(byte: u8) bool {
    if (byte <= ' ' or byte >= 0x7f) return false;
    return switch (byte) {
        '=', '%', '\\' => false,
        else => true,
    };
}

/// Whether every placeholder in a whole-value run formats to nothing.
fn groupEmpty(comptime group: []const Segment, args: anytype) bool {
    inline for (group) |part| switch (part.kind) {
        .literal => unreachable,
        .value => if (std.fmt.count("{" ++ part.text ++ "}", .{args[part.arg]}) != 0) return false,
        .escaped => {
            const bytes: []const u8 = args[part.arg];
            if (bytes.len != 0) return false;
        },
    };
    return true;
}

/// Append one record payload to `list`. A field whose placeholders all format
/// to nothing is written as `empty_text`; an empty string beside other text
/// writes nothing.
pub fn appendRecord(
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error!void {
    const parts = comptime segments(fmt, @TypeOf(args));
    inline for (parts, 0..) |part, i| {
        if (part.group_len != 0 and groupEmpty(parts[i..][0..part.group_len], args))
            try list.appendSlice(allocator, empty_text);
        try appendPart(list, allocator, part, args);
    }
}

fn appendPart(
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime part: Segment,
    args: anytype,
) std.mem.Allocator.Error!void {
    switch (part.kind) {
        .literal => try list.appendSlice(allocator, part.text),
        .value => try list.print(allocator, "{" ++ part.text ++ "}", .{args[part.arg]}),
        .escaped => try appendEscaped(list, allocator, args[part.arg]),
    }
}

/// Write one record payload to a fixed writer.
pub fn writeRecord(writer: *std.Io.Writer, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    const parts = comptime segments(fmt, @TypeOf(args));
    inline for (parts, 0..) |part, i| {
        if (part.group_len != 0 and groupEmpty(parts[i..][0..part.group_len], args))
            try writer.writeAll(empty_text);
        switch (part.kind) {
            .literal => try writer.writeAll(part.text),
            .value => try writer.print("{" ++ part.text ++ "}", .{args[part.arg]}),
            .escaped => try writeEscaped(writer, args[part.arg]),
        }
    }
}

/// Copy ordinary text in spans instead of growing/checking the list per byte.
pub fn appendEscaped(list: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!void {
    var start: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (isPlain(byte)) continue;
        try list.appendSlice(allocator, bytes[start..index]);
        try list.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        start = index + 1;
    }
    try list.appendSlice(allocator, bytes[start..]);
}

pub fn writeEscaped(writer: anytype, bytes: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (isPlain(byte)) continue;
        try writer.writeAll(bytes[start..index]);
        try writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        start = index + 1;
    }
    try writer.writeAll(bytes[start..]);
}

test "record format escapes string arguments" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try appendRecord(&list, std.testing.allocator, "app.note text={s} n={} tag={s}", .{ "hello world=1", @as(u64, 7), "ok" });
    try std.testing.expectEqualStrings("app.note text=hello%20world%3D1 n=7 tag=ok", list.items);
}

test "record format span escaping agrees for every byte and both writers" {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    for (bytes) |byte| {
        if (isPlain(byte)) try expected.append(std.testing.allocator, byte) else try expected.appendSlice(std.testing.allocator, &.{ '%', hex[byte >> 4], hex[byte & 0xf] });
    }
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    try appendEscaped(&actual, std.testing.allocator, &bytes);
    try std.testing.expectEqualSlices(u8, expected.items, actual.items);
    var buffer: [768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeEscaped(&writer, &bytes);
    try std.testing.expectEqualSlices(u8, expected.items, writer.buffered());
}

test "record format keeps non-string specifiers and literal braces" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    const Kind = enum { put, get };
    try appendRecord(&list, std.testing.allocator, "app.op kind={s} set={{a}} x={d}", .{ @tagName(Kind.put), 3 });
    try std.testing.expectEqualStrings("app.op kind=put set={a} x=3", list.items);
}

test "record format writes an empty whole value as the empty marker" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try appendRecord(&list, std.testing.allocator, "app.put key={s} value={s}", .{ "", "v" });
    try std.testing.expectEqualStrings("app.put key=% value=v", list.items);

    // Inside a larger value an empty string adds nothing.
    list.clearRetainingCapacity();
    try appendRecord(&list, std.testing.allocator, "app.put key=k{s} tag={s}x", .{ "", "" });
    try std.testing.expectEqualStrings("app.put key=k tag=x", list.items);

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeRecord(&writer, "app.put key={s}", .{""});
    try std.testing.expectEqualStrings("app.put key=%", writer.buffered());
}

test "record format decides the empty marker for the whole field" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try appendRecord(&list, std.testing.allocator, "app.put key={s}{s} next={s}{s}", .{ "", "", "", "b" });
    try std.testing.expectEqualStrings("app.put key=% next=b", list.items);

    list.clearRetainingCapacity();
    const none: ?[]const u8 = "";
    try appendRecord(&list, std.testing.allocator, "app.put key={?s} n={}{s}", .{ none, @as(u8, 0), "" });
    try std.testing.expectEqualStrings("app.put key=% n=0", list.items);

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeRecord(&writer, "app.put key={s}{s}", .{ "", "" });
    try std.testing.expectEqualStrings("app.put key=%", writer.buffered());
}
