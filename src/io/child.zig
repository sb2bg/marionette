//! Simulated child processes.
//!
//! A program is a Zig function registered by name. `std.process.spawn` looks
//! up `argv[0]`, or its basename, and runs the program as a task on the
//! spawning node. Its stdio are simulated pipes. A signal ends the program by
//! canceling its task, so a program must return once an `Io` call fails with
//! `error.Canceled`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const pipe_module = @import("pipe.zig");
const resources = @import("resources.zig");
const traceField = @import("../world.zig").traceField;

/// Whether the host's `std.process.Child` can describe a simulated child.
pub const supported = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

const Pid = if (supported) std.process.Child.Id else i32;
const Sig = @FieldType(std.process.Child.Term, "signal");

pub const Program = struct {
    /// The name that `argv[0]`, or its basename, must match.
    name: []const u8,
    /// Runs the program and returns its exit code.
    main: *const fn (context: *Context) u8,
    /// Whether `Signal.term` ends the program. Other signals always do.
    ends_on_term: bool = true,

    pub const Context = struct {
        io: Io,
        pid: Pid,
        argv: []const []const u8,
        /// Null when the child runs in the spawning process's directory.
        cwd: ?[]const u8,
        /// The environment map passed to spawn, or null when spawn received
        /// none.
        environ: ?*const std.process.Environ.Map,
        /// The program may close these. Marionette closes the rest when the
        /// program ends.
        stdin: Io.File,
        stdout: Io.File,
        stderr: Io.File,
    };
};

pub const Signal = enum {
    hup,
    int,
    term,
    kill,

    pub fn sig(self: Signal) Sig {
        return switch (self) {
            .hup => .HUP,
            .int => .INT,
            .term => .TERM,
            .kill => .KILL,
        };
    }
};

pub const SignalTarget = union(enum) {
    process: Pid,
    group: Pid,
};

pub const Child = struct {
    owner: resources.Owner,
    arena: std.heap.ArenaAllocator,
    program: *const Program,
    pid: Pid,
    pgid: Pid,
    context: Program.Context,
    future: Io.Future(u8),
    task_id: u64,
    /// The logical directory relative paths resolve against in the child's
    /// I/O: "." for the root. Allocated in `arena`.
    cwd_path: []const u8,
    signal: ?Signal = null,
    exited: bool = false,
    /// A node stop discarded it. Its program may still be running on the
    /// task that triggered the stop, so it must not touch the node.
    discarded: bool = false,

    pub fn deinit(self: *Child, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// The process group of tasks that are not simulated children.
const root_group: Pid = 1;

pub fn Ops(comptime Backend: type) type {
    return struct {
        const pipe_ops = pipe_module.Ops(Backend);

        fn backendFromUserdata(userdata: ?*anyopaque) *Backend {
            return @ptrCast(@alignCast(userdata.?));
        }

        fn findProgram(backend: *Backend, argv0: []const u8) ?*const Program {
            const base = std.fs.path.basename(argv0);
            for (backend.programs) |*program| {
                if (std.mem.eql(u8, program.name, argv0)) return program;
            }
            for (backend.programs) |*program| {
                if (std.mem.eql(u8, program.name, base)) return program;
            }
            return null;
        }

        fn findChild(backend: *Backend, pid: Pid) ?usize {
            for (backend.resources.children.items, 0..) |child, index| {
                if (child.pid == pid) return index;
            }
            return null;
        }

        /// Whether `pgid` names the root group or the group of a child that
        /// has not been waited for yet.
        fn groupExists(backend: *Backend, pgid: Pid) bool {
            if (pgid == root_group) return true;
            for (backend.resources.children.items) |child| {
                if (child.pgid == pgid) return true;
            }
            return false;
        }

        /// Whether a child with `pid` has not been waited for yet.
        pub fn isUnreaped(backend: *Backend, pid: i64) bool {
            return findChild(backend, @intCast(pid)) != null;
        }

        /// The working directory of the calling task: its program's, or the
        /// root outside of a program.
        pub fn callerCwd(backend: *Backend) []const u8 {
            const runtime = backend.task_runtime orelse return ".";
            const task_id = runtime.currentTaskId() orelse return ".";
            for (backend.resources.children.items) |child| {
                if (child.task_id == task_id) return child.cwd_path;
            }
            return ".";
        }

        /// The process ID of the program whose own task is calling, if any.
        pub fn callerPid(backend: *Backend) ?i64 {
            const runtime = backend.task_runtime orelse return null;
            const task_id = runtime.currentTaskId() orelse return null;
            for (backend.resources.children.items) |child| {
                if (child.task_id == task_id) return child.pid;
            }
            return null;
        }

        /// The process group of the calling task: its program's group, or
        /// the root group outside of a program.
        fn callerGroup(backend: *Backend) Pid {
            const runtime = backend.task_runtime orelse return root_group;
            const task_id = runtime.currentTaskId() orelse return root_group;
            for (backend.resources.children.items) |child| {
                if (child.task_id == task_id and child.signal == null) return child.pgid;
            }
            return root_group;
        }

        const Stdio = struct {
            parent: ?Io.File = null,
            child: Io.File,
        };

        fn makeStdio(
            backend: *Backend,
            owner: pipe_module.Owner,
            side: pipe_module.Side,
            stdio: std.process.SpawnOptions.StdIo,
        ) std.process.SpawnError!Stdio {
            const child_reads = side == .read;
            switch (stdio) {
                .pipe => {
                    const ends = pipe_ops.create(backend, owner, .reader, true, true) catch return error.SystemResources;
                    const result: Stdio = if (child_reads)
                        .{ .parent = ends.write.?, .child = ends.read.? }
                    else
                        .{ .parent = ends.read.?, .child = ends.write.? };
                    return childOwned(backend, result);
                },
                .ignore, .inherit, .close => {
                    if (child_reads) {
                        const ends = pipe_ops.create(backend, owner, .reader, true, false) catch return error.SystemResources;
                        return childOwned(backend, .{ .child = ends.read.? });
                    }
                    const sink: pipe_module.Sink = if (stdio == .inherit) .inherited else .discard;
                    const ends = pipe_ops.create(backend, owner, sink, false, true) catch return error.SystemResources;
                    return childOwned(backend, .{ .child = ends.write.? });
                },
                .file => {
                    backend.unmodeled("process_spawn_stdio_file");
                    return error.OperationUnsupported;
                },
            }
        }

        /// The child's end closes when the child ends, not when the program
        /// that spawned it does.
        fn childOwned(backend: *Backend, stdio: Stdio) Stdio {
            backend.untagProgramHandle(stdio.child.handle);
            return stdio;
        }

        /// Notes an option the simulator does not model, so strict runs fail, and
        /// rejects it.
        fn unsupported(backend: *Backend, comptime operation: []const u8) std.process.SpawnError {
            backend.unmodeled(operation);
            return error.OperationUnsupported;
        }

        /// Resolves `path` against the caller's working directory into
        /// operation scratch, and checks that it names a directory.
        fn checkedCwd(backend: *Backend, path: []const u8) std.process.SpawnError![]u8 {
            const resolved = backend.resolvePathAlloc(Io.Dir.cwd(), path, .directory) catch |err| return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.InvalidPath, error.DirectoryRemoved => error.FileNotFound,
                error.InvalidDirHandle => error.NotDir,
            };
            defer backend.allocator.free(resolved);
            const scratch = backend.allocOpScratch(resolved.len) catch return error.SystemResources;
            errdefer backend.freeOpScratch(scratch);
            @memcpy(scratch, resolved);
            // Spawn is no cancellation point, as on a real system.
            const io = backend.io();
            const protection = Io.swapCancelProtection(io, .blocked);
            defer _ = Io.swapCancelProtection(io, protection);
            if (backend.statDirectory(scratch)) |stat| {
                if (stat != null) return scratch;
            } else |err| return diskSpawnError(err);
            // A path that exists but is no directory is NotDir.
            _ = backend.disk.stat(.{ .path = scratch }) catch |err| return switch (err) {
                error.FileNotFound => error.FileNotFound,
                else => diskSpawnError(err),
            };
            return error.NotDir;
        }

        fn diskSpawnError(err: anyerror) std.process.SpawnError {
            return switch (err) {
                error.FileNotFound => error.FileNotFound,
                error.NotDir => error.NotDir,
                error.AccessDenied => error.AccessDenied,
                error.OutOfMemory => error.SystemResources,
                else => error.FileSystem,
            };
        }

        fn closeFiles(backend: *Backend, files: []const ?Io.File) void {
            for (files) |file| if (file) |pipe_end| pipe_ops.closeHandle(backend, pipe_end.handle);
        }

        pub fn spawn(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return error.OperationUnsupported;
            if (options.argv.len == 0) return error.InvalidExe;
            if (options.exe == .file) return unsupported(backend, "process_spawn_exe_file");
            if (options.start_suspended) return unsupported(backend, "process_spawn_start_suspended");
            if (options.inherit_files.len > 0 or options.inherit_dirs.len > 0)
                return unsupported(backend, "process_spawn_inherit_handles");
            const name = switch (options.exe) {
                .explicit => |explicit| explicit.path,
                .detect, .search, .path, .file => options.argv[0],
            };
            const program = findProgram(backend, name) orelse return error.FileNotFound;
            const pid = backend.next_pid;
            const pgid = if (options.pgid) |requested| if (requested == 0) pid else requested else callerGroup(backend);
            // As setpgid(2) fails with EPERM, a child may join only a group
            // that exists.
            if (pgid != pid and !groupExists(backend, pgid)) return error.PermissionDenied;

            // Relative to the spawner's own working directory, as chdir in
            // the forked child resolves it. Checking that it exists can wait
            // on the disk, so the path lives in operation scratch, which the
            // reaper frees if a node stop kills the spawner meanwhile.
            const cwd_scratch: ?[]u8 = switch (options.cwd) {
                .path => |path| try checkedCwd(backend, path),
                .inherit, .dir => null,
            };
            defer if (cwd_scratch) |scratch| backend.freeOpScratch(scratch);

            const child = backend.allocator.create(Child) catch return error.SystemResources;
            child.* = .{
                .owner = backend.processOwner(),
                .arena = .init(backend.allocator),
                .program = program,
                .pid = pid,
                .pgid = pgid,
                .context = undefined,
                .future = undefined,
                .task_id = undefined,
                .cwd_path = undefined,
            };
            errdefer child.deinit(backend.allocator);
            const arena = child.arena.allocator();
            const argv = arena.alloc([]const u8, options.argv.len) catch return error.SystemResources;
            for (argv, options.argv) |*copy, arg| copy.* = arena.dupe(u8, arg) catch return error.SystemResources;
            const cwd: ?[]const u8 = switch (options.cwd) {
                .inherit => null,
                .path => |path| arena.dupe(u8, path) catch return error.SystemResources,
                .dir => |dir| arena.dupe(u8, backend.directoryPath(dir) orelse return error.NotDir) catch
                    return error.SystemResources,
            };
            child.cwd_path = switch (options.cwd) {
                .inherit => arena.dupe(u8, callerCwd(backend)) catch return error.SystemResources,
                .path => arena.dupe(u8, cwd_scratch.?) catch return error.SystemResources,
                .dir => cwd.?,
            };
            const environ: ?*const std.process.Environ.Map = if (options.environ_map) |map| environ: {
                const copy = arena.create(std.process.Environ.Map) catch return error.SystemResources;
                copy.* = map.clone(arena) catch return error.SystemResources;
                break :environ copy;
            } else null;

            const owner: pipe_module.Owner = .{ .pid = pid, .program = program.name };
            const stdin = try makeStdio(backend, owner, .read, options.stdin);
            errdefer closeFiles(backend, &.{ stdin.parent, stdin.child });
            const stdout = try makeStdio(backend, owner, .write, options.stdout);
            errdefer closeFiles(backend, &.{ stdout.parent, stdout.child });
            const stderr = try makeStdio(backend, owner, .write, options.stderr);
            errdefer closeFiles(backend, &.{ stderr.parent, stderr.child });

            child.context = .{
                .io = backend.io(),
                .pid = pid,
                .argv = argv,
                .cwd = cwd,
                .environ = environ,
                .stdin = stdin.child,
                .stdout = stdout.child,
                .stderr = stderr.child,
            };
            const held = &backend.resources;
            held.children.ensureUnusedCapacity(backend.allocator, 1) catch return error.SystemResources;
            // A node stop moves every child to `discarded_children` and must
            // not fail, so room for this one is reserved now.
            held.discarded_children.ensureTotalCapacity(
                backend.allocator,
                held.discarded_children.items.len + held.children.items.len + 1,
            ) catch return error.SystemResources;
            child.future = backend.io().concurrent(run, .{ backend, child }) catch return error.SystemResources;
            child.task_id = backend.futureTaskId(child.future.any_future.?);
            backend.resources.children.appendAssumeCapacity(child);
            backend.next_pid += 1;
            backend.world.recordFields("io.process.spawn", &.{
                traceField("pid", .{ .uint = @intCast(pid) }),
                traceField("pgid", .{ .uint = @intCast(pgid) }),
                traceField("program", .{ .text = program.name }),
            }) catch |err| backend.world.latchRecordingFailure(err);
            return .{
                .id = pid,
                .thread_handle = {},
                .stdin = stdin.parent,
                .stdout = stdout.parent,
                .stderr = stderr.parent,
                .request_resource_usage_statistics = false,
            };
        }

        fn run(backend: *Backend, child: *Child) u8 {
            const code = child.program.main(&child.context);
            child.exited = true;
            // A node stop already closed everything the child held.
            if (child.discarded) return code;
            closeChildStdio(backend, child);
            // Its other files, sockets, and locks close as its exit would.
            backend.closeProgramHandles(child.pid);
            return code;
        }

        fn closeChildStdio(backend: *Backend, child: *Child) void {
            closeFiles(backend, &.{ child.context.stdin, child.context.stdout, child.context.stderr });
        }

        fn deliver(backend: *Backend, child: *Child, which: Signal) void {
            if (child.exited or child.signal != null) return;
            if (which == .term and !child.program.ends_on_term) return;
            child.signal = which;
            closeChildStdio(backend, child);
            backend.requestFutureCancel(child.future.any_future.?);
        }

        /// Sends `signal` to the child with the target's process ID, or to
        /// each child in the target's group. Returns the number of children
        /// that the target matched.
        pub fn signal(backend: *Backend, target: SignalTarget, which: Signal) usize {
            var matched: usize = 0;
            for (backend.resources.children.items) |child| {
                const hit = switch (target) {
                    .process => |pid| child.pid == pid,
                    .group => |pgid| child.pgid == pgid,
                };
                if (!hit) continue;
                matched += 1;
                deliver(backend, child, which);
            }
            return matched;
        }

        fn reap(backend: *Backend, index: usize, std_child: *std.process.Child) std.process.Child.Term {
            const child = backend.resources.children.orderedRemove(index);
            const code = child.future.await(backend.io());
            const term: std.process.Child.Term = if (child.signal) |sig|
                .{ .signal = sig.sig() }
            else
                .{ .exited = code };
            backend.world.recordFields("io.process.exit", &.{
                traceField("pid", .{ .uint = @intCast(child.pid) }),
                traceField("term", .{ .literal = @tagName(term) }),
                switch (term) {
                    .exited => |exit_code| traceField("code", .{ .uint = exit_code }),
                    .signal => traceField("signal", .{ .literal = @tagName(child.signal.?) }),
                    else => unreachable,
                },
            }) catch |err| backend.world.latchRecordingFailure(err);
            child.deinit(backend.allocator);
            release(backend, std_child);
            return term;
        }

        /// Closes the parent's stdio and clears the child's ID, as std does
        /// once a child has been waited for.
        fn release(backend: *Backend, std_child: *std.process.Child) void {
            closeFiles(backend, &.{ std_child.stdin, std_child.stdout, std_child.stderr });
            std_child.stdin = null;
            std_child.stdout = null;
            std_child.stderr = null;
            std_child.id = null;
        }

        /// Reports `.unknown` for a child that a node kill discarded.
        pub fn wait(userdata: ?*anyopaque, std_child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
            const backend = backendFromUserdata(userdata);
            const pid = std_child.id.?;
            if (findChild(backend, pid)) |index| {
                try backend.waitFutureDone(backend.resources.children.items[index].future.any_future.?, true);
                if (findChild(backend, pid)) |done| return reap(backend, done, std_child);
            }
            release(backend, std_child);
            return .{ .unknown = 0 };
        }

        /// Sends `Signal.term` and waits for the child to end, as `std.process.Child.kill` does.
        pub fn kill(userdata: ?*anyopaque, std_child: *std.process.Child) void {
            const backend = backendFromUserdata(userdata);
            const pid = std_child.id.?;
            const index = findChild(backend, pid) orelse return release(backend, std_child);
            deliver(backend, backend.resources.children.items[index], .term);
            backend.waitFutureDone(backend.resources.children.items[index].future.any_future.?, false) catch unreachable;
            // A node stop during the wait discards the child, as in `wait`.
            const done = findChild(backend, pid) orelse return release(backend, std_child);
            _ = reap(backend, done, std_child);
        }

        /// Discards every child as its node stops. A child's task may be
        /// the one running the stop, so the child, and its future, stay
        /// until that task ends (`DiscardedChildKind`).
        pub fn discardChildren(backend: *Backend) void {
            const discarded = &backend.resources.discarded_children;
            for (backend.resources.children.items) |child| {
                child.discarded = true;
                child.owner.task = child.task_id;
                // Spawn reserved the room.
                discarded.appendAssumeCapacity(child);
            }
            backend.resources.children.clearRetainingCapacity();
        }
    };
}
