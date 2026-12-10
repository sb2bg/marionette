//! Resource ownership: the layer between the resource subsystems (files,
//! sockets, pipes, children, tasks, futexes) and the deterministic core.
//!
//! Every resource a simulated process holds records its `Owner` when it is
//! created: the process incarnation that holds it and, for a resource that
//! only one task can release, that task. A backend keeps them in one table,
//! a column per kind (`Backend.Resources`), and describes each kind once, as
//! a namespace of hooks. `Lifecycle` drives every phase over the kinds in one
//! fixed order, so a new kind is a new column plus its kind, and every phase
//! picks it up.
//!
//! Stopping a process runs four phases:
//!
//! 1. `exit` (the kind's `exit` hook): the process stopped (`Stop`). Each
//!    kind does what its kernel would: sockets close, or vanish on a crash;
//!    children and directory handles go; futures complete. Exit wakes tasks
//!    and sends packets, so the kind order is trace-visible.
//! 2. The scheduler destroys the process's tasks.
//! 3. `reapStopped` (the kind's `reap_stopped` hook) frees what the dead
//!    process held; `reapEndedTasks` frees each task-owned entry whose task
//!    ended, with the kind's `release` hook.
//! 4. `countHeld`: in safe builds the caller checks that the stopped
//!    incarnation holds no entry of a process-owned kind.
//!
//! Leak inventory (`leaks` hook, trace-visible) and deinit (`deinit_entry`
//! hook) walk the same kinds in the same order.
//!
//! A kind declares:
//!
//! - `field`: the name of its column in the table, whose type must be
//!   `std.ArrayList(Entry)`. `Lifecycle` rejects a table column without a
//!   kind, and a kind without a column, at compile time.
//! - `Entry`: the column's element type; it, or what it points to, has an
//!   `owner: Owner` field.
//! - `scope`: who must release it (`Scope`).
//! - `release(context, entry)` for task-scoped kinds, with an optional
//!   `reapable(entry)` that narrows which ended-task entries the reaper takes.
//! - Optional `exit(context, column, Stop)`, `reap_stopped(context, column)`,
//!   `leaks(context, column, node) !bool`, and `deinit_entry(context, entry)`.
//!
//! Storage domains own what processes on one machine share: file metadata,
//! advisory locks, and path leases (`DomainStorage` in `backend.zig`). A
//! domain's power loss marks its metadata stale once, then stops each of its
//! processes.

const std = @import("std");
const task_module = @import("task.zig");

const ProcessTaskControl = task_module.ProcessTaskControl;

/// Who holds a resource.
pub const Owner = struct {
    /// The process incarnation that created the resource. A restart begins
    /// a new incarnation, so a resource of an earlier one is a leak unless
    /// its kind outlives the process by contract.
    incarnation: u64,
    /// The task, for a resource that only that task can release (operation
    /// scratch, a task's closure, a batch wait). Null for what the whole
    /// process shares (handles, children, futures) and for the harness's
    /// main context, which is never killed and releases its own.
    task: ?u64 = null,

    /// Whether the owning task has ended, so nothing will release the
    /// resource but the reaper.
    pub fn taskEnded(self: Owner, control: ProcessTaskControl) bool {
        const task = self.task orelse return false;
        return !control.taskActive(task);
    }
};

/// How a process stopped.
pub const Stop = enum {
    /// It exited or was killed: its kernel closes what it held, so sockets
    /// send `FIN` or `RST`.
    exit,
    /// Its machine lost power: sockets vanish without a packet, and its
    /// storage domain's cached metadata goes stale.
    crash,
};

/// Who releases a kind's entries.
pub const Scope = enum {
    /// The process: its `exit` and `reap_stopped` hooks release every entry,
    /// and a stopped incarnation must hold none.
    process,
    /// The owning task, on its normal path. When the task ends without doing
    /// so (it was killed), the reaper releases the entry instead.
    task,
    /// Whoever collects it, which may be after the process stopped (a
    /// future's result record).
    collector,
};

/// The phases above over `kinds`, in their order, for the columns of
/// `Table`. `Context` is what hooks receive (the backend).
pub fn Lifecycle(comptime Context: type, comptime Table: type, comptime kinds: anytype) type {
    comptime validate(Table, kinds);
    return struct {
        /// Phase 1. Trace-visible: hooks run in kind order.
        pub fn exit(context: *Context, table: *Table, how: Stop) void {
            inline for (kinds) |Kind| {
                if (@hasDecl(Kind, "exit")) Kind.exit(context, &@field(table, Kind.field), how);
            }
        }

        /// Phase 3, for the stopped process.
        pub fn reapStopped(context: *Context, table: *Table) void {
            inline for (kinds) |Kind| {
                if (@hasDecl(Kind, "reap_stopped")) Kind.reap_stopped(context, &@field(table, Kind.field));
            }
        }

        /// Phase 3, for every process: release each task-scoped entry whose
        /// task ended without releasing it. A task can use another host's
        /// `Io`, so its entries can sit in any process's table.
        pub fn reapEndedTasks(context: *Context, table: *Table, control: ProcessTaskControl) void {
            inline for (kinds) |Kind| {
                if (Kind.scope == .task) {
                    const Reaper = struct {
                        context: *Context,
                        control: ProcessTaskControl,

                        fn reapable(self: @This(), entry: Kind.Entry) bool {
                            if (@hasDecl(Kind, "reapable") and !Kind.reapable(entry)) return false;
                            return entry.owner.taskEnded(self.control);
                        }

                        fn release(self: @This(), entry: Kind.Entry) void {
                            Kind.release(self.context, entry);
                        }
                    };
                    reapWhere(Kind.Entry, &@field(table, Kind.field), Reaper{
                        .context = context,
                        .control = control,
                    }, Reaper.reapable, Reaper.release);
                }
            }
        }

        /// Phase 4: entries of process-owned kinds that `incarnation` holds.
        pub fn countHeld(table: *const Table, incarnation: u64) usize {
            var count: usize = 0;
            inline for (kinds) |Kind| {
                if (Kind.scope == .process) {
                    for (@field(table, Kind.field).items) |entry| {
                        if (entry.owner.incarnation == incarnation) count += 1;
                    }
                }
            }
            return count;
        }

        /// Record what the application left open. Trace-visible: kinds
        /// report in order. Returns whether anything leaked.
        pub fn leaks(context: *Context, table: *Table, node: usize) !bool {
            var leaked = false;
            inline for (kinds) |Kind| {
                if (@hasDecl(Kind, "leaks")) {
                    if (try Kind.leaks(context, &@field(table, Kind.field), node)) leaked = true;
                }
            }
            return leaked;
        }

        /// Free every column. Memory only.
        pub fn deinit(context: *Context, table: *Table, allocator: std.mem.Allocator) void {
            inline for (kinds) |Kind| {
                const column = &@field(table, Kind.field);
                if (@hasDecl(Kind, "deinit_entry")) {
                    for (column.items) |entry| Kind.deinit_entry(context, entry);
                }
                column.deinit(allocator);
            }
        }
    };
}

fn validate(comptime Table: type, comptime kinds: anytype) void {
    for (@typeInfo(Table).@"struct".field_names) |name| {
        var found = 0;
        for (kinds) |Kind| {
            if (std.mem.eql(u8, Kind.field, name)) found += 1;
        }
        if (found != 1) @compileError("resource column '" ++ name ++ "' needs exactly one kind");
    }
    for (kinds) |Kind| {
        if (!@hasField(Table, Kind.field)) @compileError("resource kind names no column: " ++ Kind.field);
        if (@FieldType(Table, Kind.field) != std.ArrayList(Kind.Entry)) {
            @compileError("resource column '" ++ Kind.field ++ "' must hold its kind's Entry");
        }
        const Target = switch (@typeInfo(Kind.Entry)) {
            .pointer => |pointer| pointer.child,
            else => Kind.Entry,
        };
        if (!@hasField(Target, "owner") or @FieldType(Target, "owner") != Owner) {
            @compileError("resource entry of '" ++ Kind.field ++ "' needs an owner");
        }
        const scope: Scope = Kind.scope;
        if (scope == .task and !@hasDecl(Kind, "release")) {
            @compileError("task-scoped resource kind '" ++ Kind.field ++ "' needs release");
        }
    }
}

/// Remove each entry of `list` that `reapable` selects, releasing it with
/// `release`. Order among the survivors follows `swapRemove`, as every
/// column's own removal does.
pub fn reapWhere(
    comptime Entry: type,
    list: *std.ArrayList(Entry),
    context: anytype,
    comptime reapable: fn (@TypeOf(context), Entry) bool,
    comptime release: fn (@TypeOf(context), Entry) void,
) void {
    var index: usize = 0;
    while (index < list.items.len) {
        const entry = list.items[index];
        if (!reapable(context, entry)) {
            index += 1;
            continue;
        }
        _ = list.swapRemove(index);
        release(context, entry);
    }
}

const TestEntry = struct {
    owner: Owner,
    value: u8,
};

const TestContext = struct {
    log: std.ArrayList(u8) = .empty,
    released: u32 = 0,
    ended_task: u64 = 0,

    fn note(self: *TestContext, byte: u8) void {
        self.log.append(std.testing.allocator, byte) catch @panic("test log");
    }
};

const TestTable = struct {
    sockets: std.ArrayList(TestEntry) = .empty,
    scratch: std.ArrayList(TestEntry) = .empty,
    results: std.ArrayList(TestEntry) = .empty,
};

const SocketKind = struct {
    pub const field = "sockets";
    pub const Entry = TestEntry;
    pub const scope: Scope = .process;

    pub fn exit(context: *TestContext, column: *std.ArrayList(Entry), how: Stop) void {
        context.note(if (how == .crash) 'C' else 'S');
        column.clearRetainingCapacity();
    }

    pub fn leaks(context: *TestContext, column: *std.ArrayList(Entry), _: usize) !bool {
        context.note('s');
        return column.items.len != 0;
    }
};

const ScratchKind = struct {
    pub const field = "scratch";
    pub const Entry = TestEntry;
    pub const scope: Scope = .task;

    pub fn reapable(entry: Entry) bool {
        return entry.value != 0;
    }

    pub fn release(context: *TestContext, entry: Entry) void {
        context.released += entry.value;
    }

    pub fn leaks(context: *TestContext, _: *std.ArrayList(Entry), _: usize) !bool {
        context.note('x');
        return false;
    }
};

const ResultKind = struct {
    pub const field = "results";
    pub const Entry = TestEntry;
    pub const scope: Scope = .collector;

    pub fn exit(context: *TestContext, _: *std.ArrayList(Entry), _: Stop) void {
        context.note('R');
    }
};

const TestLifecycle = Lifecycle(TestContext, TestTable, .{ SocketKind, ScratchKind, ResultKind });

fn testTaskActive(ptr: *const anyopaque, task_id: u64) bool {
    const context: *const TestContext = @ptrCast(@alignCast(ptr));
    return task_id != context.ended_task;
}

fn testKillProcess(_: *anyopaque, _: task_module.ProcessId) void {}

const test_vtable: ProcessTaskControl.VTable = .{
    .kill_process = testKillProcess,
    .task_active = testTaskActive,
};

test "an owner without a task never ends with a task" {
    var context: TestContext = .{};
    const control: ProcessTaskControl = .{ .ptr = &context, .vtable = &test_vtable };
    const owner: Owner = .{ .incarnation = 0 };
    try std.testing.expect(!owner.taskEnded(control));
}

test "lifecycle runs each phase over the kinds in order" {
    const allocator = std.testing.allocator;
    var context: TestContext = .{ .ended_task = 7 };
    defer context.log.deinit(allocator);
    var table: TestTable = .{};
    defer TestLifecycle.deinit(&context, &table, allocator);
    const control: ProcessTaskControl = .{ .ptr = &context, .vtable = &test_vtable };

    try table.sockets.append(allocator, .{ .owner = .{ .incarnation = 1 }, .value = 1 });
    try table.results.append(allocator, .{ .owner = .{ .incarnation = 1 }, .value = 9 });
    for ([_]u8{ 2, 0, 4, 8 }, [_]?u64{ 7, 7, 3, null }) |value, task| {
        try table.scratch.append(allocator, .{ .owner = .{ .incarnation = 1, .task = task }, .value = value });
    }

    try std.testing.expectEqual(@as(usize, 1), TestLifecycle.countHeld(&table, 1));
    TestLifecycle.exit(&context, &table, .crash);
    try std.testing.expectEqualStrings("CR", context.log.items);
    TestLifecycle.reapEndedTasks(&context, &table, control);
    // Task 7 ended: its reapable entry goes. The entry `reapable` declines
    // stays, as do a live task's and the main context's.
    try std.testing.expectEqual(@as(u32, 2), context.released);
    try std.testing.expectEqual(@as(usize, 3), table.scratch.items.len);
    try std.testing.expectEqual(@as(usize, 0), TestLifecycle.countHeld(&table, 1));
    try std.testing.expect(!try TestLifecycle.leaks(&context, &table, 0));
    try std.testing.expectEqualStrings("CRsx", context.log.items);
}

test "reapWhere keeps survivors in swapRemove order" {
    var list: std.ArrayList(TestEntry) = .empty;
    defer list.deinit(std.testing.allocator);
    for ([_]u8{ 1, 2, 3, 4, 5 }) |value| {
        try list.append(std.testing.allocator, .{ .owner = .{ .incarnation = 0 }, .value = value });
    }
    var released: u32 = 0;
    const Context = struct {
        released: *u32,
        fn even(self: @This(), entry: TestEntry) bool {
            _ = self;
            return entry.value % 2 == 0;
        }
        fn release(self: @This(), entry: TestEntry) void {
            self.released.* += entry.value;
        }
    };
    reapWhere(TestEntry, &list, Context{ .released = &released }, Context.even, Context.release);
    try std.testing.expectEqual(@as(u32, 6), released);
    var values: [3]u8 = undefined;
    for (list.items, 0..) |entry, index| values[index] = entry.value;
    try std.testing.expectEqualSlices(u8, &.{ 1, 5, 3 }, &values);
}
