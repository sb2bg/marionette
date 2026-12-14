//! `std.Io.File` and directory operations backed by Marionette disk.

const std = @import("std");
const descriptor = @import("handles.zig");

const disk_module = @import("../disk/root.zig");
const errors = @import("errors.zig");
const Io = std.Io;
const posix_modes = @hasDecl(Io.File.Permissions, "fromMode");

pub fn Ops(comptime Backend: type) type {
    return struct {
        const net_ops = @import("net.zig").Ops(Backend);
        const pipe_ops = @import("pipe.zig").Ops(Backend);

        fn backendFromUserdata(userdata: ?*anyopaque) *Backend {
            return @ptrCast(@alignCast(userdata.?));
        }

        fn resolvePath(
            backend: *Backend,
            dir: Io.Dir,
            sub_path: []const u8,
            kind: disk_module.LogicalPathKind,
        ) ![]u8 {
            if (!backend.processIsAlive()) return error.AccessDenied;
            const path = backend.resolvePathAlloc(dir, sub_path, kind) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.InvalidDirHandle => return error.AccessDenied,
                // A removed directory has no entries, so nothing resolves
                // through it; the host reports ENOENT.
                error.InvalidPath, error.DirectoryRemoved => return error.FileNotFound,
            };
            // Registered as operation scratch: these paths are held across
            // disk-latency suspension points, and a task killed while parked
            // never runs the caller's defer.
            backend.registerOpScratch(path) catch {
                backend.allocator.free(path);
                return error.SystemResources;
            };
            return path;
        }

        fn buildDirectoryStat(backend: *Backend, stat: disk_module.DiskStatDirResult) Io.File.Stat {
            return .{
                .inode = @bitCast(stat.inode),
                .nlink = 1,
                .size = 0,
                .permissions = permissionsOf(stat.mode, .default_dir),
                .kind = .directory,
                .atime = Io.Timestamp.fromNanoseconds(@intCast(stat.atime_ns)),
                .mtime = Io.Timestamp.fromNanoseconds(@intCast(stat.mtime_ns)),
                .ctime = .zero,
                .block_size = @intCast(@min(backend.sector_size, std.math.maxInt(Io.File.BlockSize))),
            };
        }

        fn cachedFileMetaForDirEntry(backend: *Backend, base: []const u8, name: []const u8) ?*Backend.FileMeta {
            for (backend.fileStore().files.items) |file_meta| {
                if (file_meta.deleted) continue;
                const child_name = if (std.mem.eql(u8, base, ".")) b: {
                    if (std.mem.indexOfScalar(u8, backend.currentFilePath(file_meta), '/') != null) continue;
                    break :b backend.currentFilePath(file_meta);
                } else b: {
                    if (!std.mem.startsWith(u8, backend.currentFilePath(file_meta), base)) continue;
                    if (backend.currentFilePath(file_meta).len <= base.len or backend.currentFilePath(file_meta)[base.len] != '/') continue;
                    const relative = backend.currentFilePath(file_meta)[base.len + 1 ..];
                    if (std.mem.indexOfScalar(u8, relative, '/') != null) continue;
                    break :b relative;
                };
                if (std.mem.eql(u8, child_name, name)) return file_meta;
            }
            return null;
        }

        pub fn simDirCreateDir(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            permissions: Io.Dir.Permissions,
        ) Io.Dir.CreateDirError!void {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.createDirectory(path) catch |err| return mapCreateDirError(err);
            if (permissions != Io.Dir.Permissions.default_dir) {
                backend.disk.setMode(.{ .path = path, .mode = modeOf(permissions) }) catch |err| return mapCreateDirError(err);
            }
        }

        pub fn simDirCreateDirPath(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            permissions: Io.Dir.Permissions,
        ) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            // The requested mode applies to every directory this call creates.
            const mode = if (permissions != Io.Dir.Permissions.default_dir) modeOf(permissions) else null;
            return backend.createDirectoryPath(path, mode) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => return error.SystemResources,
                error.PathAlreadyExists => return error.PathAlreadyExists,
                error.FileNotFound => return error.FileNotFound,
                error.NotDir => return error.NotDir,
                else => return error.Unexpected,
            };
        }

        /// Changes a host makes through a handle to a removed directory reach
        /// only the removed directory, never one recreated at its path.
        fn namesRemovedDirectory(backend: *Backend, dir: Io.Dir, sub_path: []const u8) bool {
            return std.mem.eql(u8, sub_path, ".") and backend.directoryHandleRemoved(dir);
        }

        /// The simulated disk stores permissions as POSIX modes.
        fn modeOf(permissions: Io.File.Permissions) u32 {
            if (!posix_modes) return 0o666;
            return @intCast(permissions.toMode());
        }

        fn permissionsOf(mode: ?u32, default: Io.File.Permissions) Io.File.Permissions {
            if (!posix_modes) return default;
            return if (mode) |value| .fromMode(@intCast(value)) else default;
        }

        pub fn simFileSetPermissions(userdata: ?*anyopaque, file: Io.File, permissions: Io.File.Permissions) Io.File.SetPermissionsError!void {
            if (@sizeOf(Io.File.Permissions) == 0) return;
            const backend = backendFromUserdata(userdata);
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            if (Backend.fileDirectoryPath(state)) |path| {
                if (backend.fileDirectoryRemoved(state)) return;
                backend.disk.setMode(.{ .path = path, .mode = modeOf(permissions) }) catch |err| return backend.faultEffect("set_permissions", err, errors.mapDiskSetPermissionsError(err));
                return;
            }
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            var lease = acquireFilePathLease(backend, backend.fileMeta(state)) catch |err| switch (err) {
                error.OutOfMemory => return error.Unexpected,
                error.FileDeleted => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            backend.disk.setMode(.{ .path = lease.path, .mode = modeOf(permissions) }) catch |err| return backend.faultEffect("set_permissions", err, errors.mapDiskSetPermissionsError(err));
        }

        pub fn simDirSetPermissions(userdata: ?*anyopaque, dir: Io.Dir, permissions: Io.Dir.Permissions) Io.Dir.SetPermissionsError!void {
            if (@sizeOf(Io.Dir.Permissions) == 0) return;
            const backend = backendFromUserdata(userdata);
            if (namesRemovedDirectory(backend, dir, ".")) return;
            const path = resolvePath(backend, dir, ".", .directory) catch |err| switch (err) {
                error.AccessDenied => return error.AccessDenied,
                error.FileNotFound, error.SystemResources => return error.Unexpected,
            };
            defer backend.freeOpScratch(path);
            backend.disk.setMode(.{ .path = path, .mode = modeOf(permissions) }) catch |err| return backend.faultEffect("set_permissions", err, errors.mapDiskSetPermissionsError(err));
        }

        pub fn simDirSetFilePermissions(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            permissions: Io.File.Permissions,
            _: Io.Dir.SetFilePermissionsOptions,
        ) Io.Dir.SetFilePermissionsError!void {
            if (@sizeOf(Io.File.Permissions) == 0) return;
            const backend = backendFromUserdata(userdata);
            if (namesRemovedDirectory(backend, dir, sub_path)) return;
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| switch (err) {
                error.AccessDenied => return error.AccessDenied,
                // The error set has no FileNotFound, as for the host backend.
                error.FileNotFound, error.SystemResources => return error.Unexpected,
            };
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.Unexpected,
            };
            defer backend.releaseFilePathLease(path);
            backend.disk.setMode(.{ .path = path, .mode = modeOf(permissions) }) catch |err| return backend.faultEffect("set_permissions", err, errors.mapDiskSetPermissionsError(err));
        }

        pub fn simDirCreateDirPathOpen(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            permissions: Io.Dir.Permissions,
            options: Io.Dir.OpenOptions,
        ) Io.Dir.CreateDirPathOpenError!Io.Dir {
            _ = try simDirCreateDirPath(userdata, dir, sub_path, permissions);
            return try simDirOpenDir(userdata, dir, sub_path, options);
        }

        pub fn simDirOpenDir(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.OpenOptions,
        ) Io.Dir.OpenError!Io.Dir {
            _ = options.access_sub_paths;
            _ = options.follow_symlinks;
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            return backend.openDirectoryHandle(path, options.iterate) catch |err| switch (err) {
                error.Canceled => error.Canceled,
                error.OutOfMemory => error.SystemResources,
                error.FileNotFound => error.FileNotFound,
                error.NotDir => error.NotDir,
                else => error.Unexpected,
            };
        }

        pub fn simDirCreateFile(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.CreateFileOptions,
        ) Io.File.OpenError!Io.File {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .file) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.reserveFileMutationPaths(path, null) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            var path_reserved = true;
            defer if (path_reserved) backend.releaseFileMutationPaths(path, null);
            if (backend.directoryExists(path) catch |err| return backend.faultEffect("open", err, mapDiskOpenError(err))) return error.IsDir;
            try requireParentDirectory(backend, path);
            const existing_index = findOrDiscoverFileMeta(backend, path) catch |err| {
                return backend.faultEffect("open", err, errors.mapDiskOpenError(err));
            };
            const file_index = if (existing_index) |index| {
                if (options.exclusive) return error.PathAlreadyExists;
                if (backend.isSocketFile(backend.fileStore().files.items[index])) return error.NoDevice;
                backend.releaseFileMutationPaths(path, null);
                path_reserved = false;
                const file = backend.openFileHandle(
                    index,
                    options.read,
                    true,
                    options.lock,
                    options.lock_nonblocking,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.SystemResources,
                    error.WouldBlock => return error.WouldBlock,
                    error.Canceled => return error.Canceled,
                };
                errdefer backend.retireFileHandle(file.handle);
                const meta = backend.fileStore().files.items[index];
                if (meta.deleted) return error.FileNotFound;
                if (options.truncate) {
                    var reservation = acquireFilePathReservation(backend, meta) catch |err| switch (err) {
                        error.OutOfMemory => return error.SystemResources,
                        error.FileDeleted => return error.FileNotFound,
                        error.Canceled => return error.Canceled,
                    };
                    defer reservation.deinit();
                    const old_len = meta.len;
                    backend.disk.setLength(.{
                        .path = reservation.path,
                        .len = 0,
                    }) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return backend.faultEffect("open", err, errors.mapDiskOpenError(err)),
                    };
                    meta.len = 0;
                    if (old_len != 0) meta.mtime = backend.nowTimestamp();
                }
                return file;
            } else b: {
                backend.disk.write(.{ .path = path, .offset = 0, .bytes = &.{} }) catch |err| {
                    return backend.faultEffect("open", err, errors.mapDiskOpenError(err));
                };
                if (options.permissions != Io.File.Permissions.default_file) {
                    backend.disk.setMode(.{ .path = path, .mode = modeOf(options.permissions) }) catch |err| {
                        return backend.faultEffect("open", err, errors.mapDiskOpenError(err));
                    };
                }
                const index = backend.createFileMeta(path) catch return error.SystemResources;
                const stat_result = backend.disk.stat(.{ .path = path }) catch |err| {
                    backend.discardFileMeta(index);
                    return backend.faultEffect("open", err, errors.mapDiskOpenError(err));
                };
                backend.fileStore().files.items[index].len = stat_result.size;
                backend.fileStore().files.items[index].inode = stat_result.inode;
                backend.clearSocketInode(stat_result.inode);
                backend.releaseFileMutationPaths(path, null);
                path_reserved = false;
                break :b index;
            };

            const file = backend.openFileHandle(
                file_index,
                options.read,
                true,
                options.lock,
                options.lock_nonblocking,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.WouldBlock => error.WouldBlock,
                error.Canceled => error.Canceled,
            };
            errdefer backend.retireFileHandle(file.handle);
            if (backend.fileStore().files.items[file_index].deleted) return error.FileNotFound;
            return file;
        }

        pub fn simDirOpenFile(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (options.path_only) return error.AccessDenied;
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            var path_leased = true;
            defer if (path_leased) backend.releaseFilePathLease(path);
            if (backend.statDirectory(path) catch |err| return mapDiskOpenError(err)) |stat| {
                if (!options.allow_directory or options.isWrite()) return error.IsDir;
                return backend.openDirectoryFileHandle(path, stat.inode) catch return error.SystemResources;
            }
            const file_index = (findOrDiscoverFileMeta(backend, path) catch |err| {
                return backend.faultEffect("open", err, errors.mapDiskOpenError(err));
            }) orelse return error.FileNotFound;
            if (backend.isSocketFile(backend.fileStore().files.items[file_index])) return error.NoDevice;
            backend.releaseFilePathLease(path);
            path_leased = false;
            const file = backend.openFileHandle(
                file_index,
                options.isRead(),
                options.isWrite(),
                options.lock,
                options.lock_nonblocking,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.WouldBlock => error.WouldBlock,
                error.Canceled => error.Canceled,
            };
            errdefer backend.retireFileHandle(file.handle);
            if (backend.fileStore().files.items[file_index].deleted) return error.FileNotFound;
            return file;
        }

        pub fn simDirClose(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
            const backend = backendFromUserdata(userdata);
            for (dirs) |dir| backend.closeDirectoryHandle(dir);
        }

        pub fn simDirStat(
            userdata: ?*anyopaque,
            dir: Io.Dir,
        ) Io.Dir.StatError!Io.Dir.Stat {
            const backend = backendFromUserdata(userdata);
            const path = backend.directoryPath(dir) orelse return error.AccessDenied;
            return statOpenedDirectory(backend, path, backend.directoryHandleInode(dir));
        }

        /// Stat the directory a handle opened. Its stored path names it
        /// only until the directory is removed; after that the path may
        /// name a replacement, whose inode the handle must not report. Like
        /// a deleted file's handle, a removed directory's reports
        /// AccessDenied.
        fn statOpenedDirectory(
            backend: *Backend,
            path: []const u8,
            opened: ?u64,
        ) error{ Canceled, AccessDenied }!Io.File.Stat {
            const stat = backend.disk.statDir(.{ .path = path }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.AccessDenied,
            };
            if (opened) |inode| {
                if (stat.inode != inode) return error.AccessDenied;
            }
            return buildDirectoryStat(backend, stat);
        }

        pub fn simDirStatFile(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.StatFileOptions,
        ) Io.Dir.StatFileError!Io.File.Stat {
            _ = options.follow_symlinks;
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            defer backend.releaseFilePathLease(path);
            if (backend.disk.statDir(.{ .path = path })) |stat| {
                return buildDirectoryStat(backend, stat);
            } else |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound => {},
                else => return error.FileNotFound,
            }
            // Discovery failures other than not-found collapse to
            // FileNotFound here: StatFileError has no closer member for a
            // crashed or unavailable disk.
            const file_index = (findOrDiscoverFileMeta(backend, path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) orelse return error.FileNotFound;
            return buildFileStat(backend, file_index);
        }

        pub fn simDirAccess(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.AccessOptions,
        ) Io.Dir.AccessError!void {
            if (options.execute) return error.AccessDenied;
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            defer backend.releaseFilePathLease(path);
            if (backend.directoryExists(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) return;
            _ = (findOrDiscoverFileMeta(backend, path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) orelse return error.FileNotFound;
        }

        pub fn simDirRead(
            userdata: ?*anyopaque,
            reader: *Io.Dir.Reader,
            entries: []Io.Dir.Entry,
        ) Io.Dir.Reader.Error!usize {
            const backend = backendFromUserdata(userdata);
            if (!backend.directoryHandleCanIterate(reader.dir)) return error.AccessDenied;
            const base = backend.directoryPath(reader.dir) orelse return error.AccessDenied;
            if (reader.state == .reset) {
                reader.index = 0;
                reader.state = .reading;
            }
            // A removed directory lists no entries, as on a host.
            if (backend.directoryHandleRemoved(reader.dir)) {
                reader.end = 0;
                reader.state = .finished;
            }
            if (reader.state == .finished or entries.len == 0) return 0;

            var listing = backend.disk.readDir(.{
                .allocator = backend.allocator,
                .path = base,
            }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => return error.SystemResources,
                else => return error.AccessDenied,
            };
            defer listing.deinit();

            const candidate_count = listing.entries.len;
            var output_count: usize = 0;
            var name_offset: usize = 0;
            while (reader.index < candidate_count and output_count < entries.len) {
                const candidate = listing.entries[reader.index];
                reader.index += 1;
                const name = candidate.name;
                if (name.len > reader.buffer.len) return error.SystemResources;
                if (name_offset + name.len > reader.buffer.len) {
                    reader.index -= 1;
                    break;
                }
                @memcpy(reader.buffer[name_offset..][0..name.len], name);
                const cached = if (candidate.kind == .file) cachedFileMetaForDirEntry(backend, base, name) else null;
                entries[output_count] = .{
                    .name = reader.buffer[name_offset..][0..name.len],
                    .kind = switch (candidate.kind) {
                        .file => if (backend.fileStore().socket_inodes.contains(if (cached) |meta| meta.inode else candidate.inode)) .unix_domain_socket else .file,
                        .directory => .directory,
                    },
                    .inode = @bitCast(if (cached) |meta| meta.inode else candidate.inode),
                };
                name_offset += name.len;
                output_count += 1;
            }
            reader.end = name_offset;
            if (reader.index >= candidate_count) reader.state = .finished;
            return output_count;
        }

        pub fn simDirDeleteFile(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
        ) Io.Dir.DeleteFileError!void {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .file) catch |err| return err;
            defer backend.freeOpScratch(path);
            backend.reserveFileMutationPaths(path, null) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            defer backend.releaseFileMutationPaths(path, null);
            if (backend.directoryExists(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) return error.IsDir;
            const index = (findOrDiscoverFileMeta(backend, path) catch |err| {
                return backend.faultEffect("delete_file", err, errors.mapDiskDeleteError(err));
            }) orelse return error.FileNotFound;
            backend.disk.delete(.{ .path = path }) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return backend.faultEffect("delete_file", err, errors.mapDiskDeleteError(err)),
            };

            backend.discardFileIdentity(index);
        }

        pub fn simDirDeleteDir(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
        ) Io.Dir.DeleteDirError!void {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            if (std.mem.eql(u8, path, ".")) return error.AccessDenied;
            backend.reserveFileMutationPaths(path, null) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            defer backend.releaseFileMutationPaths(path, null);
            backend.disk.deleteDir(.{ .path = path }) catch |err| return backend.faultEffect("delete_dir", err, errors.mapDiskDeleteDirError(err));
        }

        pub fn simDirRename(
            userdata: ?*anyopaque,
            old_dir: Io.Dir,
            old_sub_path: []const u8,
            new_dir: Io.Dir,
            new_sub_path: []const u8,
        ) Io.Dir.RenameError!void {
            renamePaths(userdata, old_dir, old_sub_path, new_dir, new_sub_path, false) catch |err| switch (err) {
                // Only a preserving rename refuses an existing destination.
                error.PathAlreadyExists, error.OperationUnsupported => unreachable,
                else => |other| return other,
            };
        }

        /// Rename that fails with `PathAlreadyExists` instead of replacing.
        /// Both paths are reserved before the check, so no task can create the
        /// destination between the check and the rename.
        pub fn simDirRenamePreserve(
            userdata: ?*anyopaque,
            old_dir: Io.Dir,
            old_sub_path: []const u8,
            new_dir: Io.Dir,
            new_sub_path: []const u8,
        ) Io.Dir.RenamePreserveError!void {
            try renamePaths(userdata, old_dir, old_sub_path, new_dir, new_sub_path, true);
        }

        fn renamePaths(
            userdata: ?*anyopaque,
            old_dir: Io.Dir,
            old_sub_path: []const u8,
            new_dir: Io.Dir,
            new_sub_path: []const u8,
            preserve: bool,
        ) Io.Dir.RenamePreserveError!void {
            const backend = backendFromUserdata(userdata);
            const old_path = resolvePath(backend, old_dir, old_sub_path, .file) catch |err| return err;
            defer backend.freeOpScratch(old_path);
            const new_path = resolvePath(backend, new_dir, new_sub_path, .file) catch |err| return err;
            defer backend.freeOpScratch(new_path);
            backend.reserveFileMutationPaths(old_path, new_path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.SystemResources,
            };
            defer backend.releaseFileMutationPaths(old_path, new_path);
            if (backend.directoryExists(old_path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) return error.IsDir;
            if (backend.directoryExists(new_path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileNotFound,
            }) {
                // A no-replace rename reports any existing destination as a
                // collision, as renameat2 and renamex_np do for directories.
                return if (preserve) error.PathAlreadyExists else error.IsDir;
            }
            const new_parent = std.fs.path.dirname(new_path) orelse ".";
            if (!std.mem.eql(u8, new_parent, ".") and
                !(backend.directoryExists(new_parent) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => return error.FileNotFound,
                }))
            {
                return error.FileNotFound;
            }
            const old_index = (findOrDiscoverFileMeta(backend, old_path) catch |err| {
                return backend.faultEffect("rename", err, errors.mapDiskRenameError(err));
            }) orelse return error.FileNotFound;
            if (preserve) {
                const existing = findOrDiscoverFileMeta(backend, new_path) catch |err| return backend.faultEffect("rename", err, errors.mapDiskRenameError(err));
                if (existing != null) return error.PathAlreadyExists;
            }
            if (std.mem.eql(u8, old_path, new_path)) return;

            const destination_identity = backend.reserveFileLockPath(new_path) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.WouldBlock => return error.FileBusy,
            };
            defer backend.releaseFileLockReservation(destination_identity);
            var prepared_meta = backend.prepareFileMetaRename(old_path, new_path) catch {
                return error.SystemResources;
            };
            defer prepared_meta.deinit(backend.allocator);
            backend.disk.rename(.{ .old_path = old_path, .new_path = new_path }) catch |err| switch (err) {
                error.FileNotFound => {
                    if (backend.fileStore().files.items[old_index].len != 0) return error.FileNotFound;
                },
                else => return backend.faultEffect("rename", err, errors.mapDiskRenameError(err)),
            };

            backend.commitFileMetaRename(new_path, &prepared_meta);
        }

        /// The named-temporary-file form of `std`'s own implementation: a
        /// randomly named file beside the destination, which `File.Atomic`
        /// renames into place. The name is a recorded random decision.
        pub fn simDirCreateFileAtomic(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            dest_path: []const u8,
            options: Io.Dir.CreateFileAtomicOptions,
        ) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
            const io = backendFromUserdata(userdata).io();
            if (Io.Dir.path.dirname(dest_path)) |dirname| {
                const new_dir = if (options.make_path)
                    dir.createDirPathOpen(io, dirname, .{}) catch |err| switch (err) {
                        error.IsDir,
                        error.Streaming,
                        error.DiskQuota,
                        error.PathAlreadyExists,
                        error.LinkQuotaExceeded,
                        error.PipeBusy,
                        error.FileTooBig,
                        error.FileLocksUnsupported,
                        error.DeviceBusy,
                        => return error.Unexpected,
                        else => |e| return e,
                    }
                else
                    try dir.openDir(io, dirname, .{});
                return atomicFileInit(io, Io.Dir.path.basename(dest_path), options.permissions, new_dir, true);
            }
            return atomicFileInit(io, dest_path, options.permissions, dir, false);
        }

        fn atomicFileInit(
            io: Io,
            dest_basename: []const u8,
            permissions: Io.File.Permissions,
            dir: Io.Dir,
            close_dir_on_deinit: bool,
        ) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
            errdefer if (close_dir_on_deinit) dir.close(io);
            while (true) {
                var random_integer: u64 = undefined;
                io.random(@ptrCast(&random_integer));
                const tmp_sub_path = std.fmt.hex(random_integer);
                const file = dir.createFile(io, &tmp_sub_path, .{
                    .permissions = permissions,
                    .exclusive = true,
                }) catch |err| switch (err) {
                    error.PathAlreadyExists, error.DeviceBusy, error.FileBusy => continue,
                    error.IsDir, error.FileTooBig, error.FileLocksUnsupported, error.PipeBusy => return error.Unexpected,
                    else => |e| return e,
                };
                return .{
                    .file = file,
                    .file_basename_hex = random_integer,
                    .dest_sub_path = dest_basename,
                    .file_open = true,
                    .file_exists = true,
                    .close_dir_on_deinit = close_dir_on_deinit,
                    .dir = dir,
                };
            }
        }

        pub fn simFileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return .{
                .inode = @intCast(descriptor.id(file.handle)),
                .nlink = 1,
                .size = 0,
                .permissions = .default_file,
                .kind = .named_pipe,
                .atime = null,
                .mtime = .zero,
                .ctime = .zero,
                .block_size = 1,
            };
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            return switch (state.target) {
                .file => |file_index| if (backend.fileMeta(state).deleted)
                    error.AccessDenied
                else
                    buildFileStat(backend, file_index),
                .directory => |directory| statOpenedDirectory(backend, directory.path, directory.inode),
            };
        }

        fn buildFileStat(backend: *Backend, file_index: usize) Io.File.Stat {
            const meta = backend.fileStore().files.items[file_index];
            return .{
                .inode = @bitCast(meta.inode),
                .nlink = 1,
                .size = meta.len,
                .permissions = permissionsOf(meta.mode, .default_file),
                .kind = if (backend.isSocketFile(meta)) .unix_domain_socket else .file,
                .atime = meta.atime,
                .mtime = meta.mtime,
                .ctime = .zero,
                .block_size = @intCast(@min(backend.sector_size, std.math.maxInt(Io.File.BlockSize))),
            };
        }

        pub fn simFileLength(userdata: ?*anyopaque, file: Io.File) Io.File.LengthError!u64 {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return error.Streaming;
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            return switch (state.target) {
                .file => if (backend.fileMeta(state).deleted) error.AccessDenied else backend.fileMeta(state).len,
                .directory => error.AccessDenied,
            };
        }

        pub fn simFileClose(userdata: ?*anyopaque, files: []const Io.File) void {
            const backend = backendFromUserdata(userdata);
            for (files) |file| {
                if (!backend.releaseHandleHold(descriptor.id(file.handle), false, backend.callerPid())) continue;
                if (backend.pipeEnd(file.handle) != null) {
                    pipe_ops.closeHandle(backend, file.handle);
                } else if (backend.connection(file.handle) != null or backend.listener(file.handle) != null) {
                    backend.retireNetHandle(file.handle);
                } else {
                    backend.retireFileHandle(file.handle);
                }
            }
        }

        pub fn simFileReadPositional(
            userdata: ?*anyopaque,
            file: Io.File,
            data: []const []u8,
            offset: u64,
        ) Io.File.ReadPositionalError!usize {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return error.Unseekable;
            const state = backend.file(file.handle) orelse return error.NotOpenForReading;
            if (state.closed or !state.read) return error.NotOpenForReading;
            if (Backend.fileDirectoryPath(state) != null) return error.IsDir;
            if (backend.fileMeta(state).deleted) return error.NotOpenForReading;

            const meta = backend.fileMeta(state);
            var lease = acquireFilePathLease(backend, meta) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.FileDeleted => return error.NotOpenForReading,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            if (offset >= meta.len) return 0;

            var cursor = offset;
            var total: usize = 0;
            for (data) |buffer| {
                if (buffer.len == 0) continue;
                if (cursor >= meta.len) break;
                const available = @min(@as(u64, @intCast(buffer.len)), meta.len - cursor);
                const read_len: usize = @intCast(available);
                readDiskBytes(backend, lease.path, buffer[0..read_len], cursor) catch |err| return backend.faultEffect("read", err, errors.mapDiskReadError(err));
                cursor += read_len;
                total += read_len;
                if (read_len < buffer.len) break;
            }
            return total;
        }

        pub fn simFileWritePositional(
            userdata: ?*anyopaque,
            file: Io.File,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
            offset: u64,
        ) Io.File.WritePositionalError!usize {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return error.Unseekable;
            const state = backend.file(file.handle) orelse return error.NotOpenForWriting;
            if (state.closed or !state.write) return error.NotOpenForWriting;
            if (Backend.fileDirectoryPath(state) != null) return error.NotOpenForWriting;
            if (backend.fileMeta(state).deleted) return error.NotOpenForWriting;

            const meta = backend.fileMeta(state);
            var lease = acquireFilePathLease(backend, meta) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.FileDeleted => return error.NotOpenForWriting,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            // A partial-sector write reads, merges, and writes back its
            // sector across disk latency; a second writer in that window
            // would lose its bytes.
            backend.lockFileWriter(lease.path) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.ProcessKilled => return error.NotOpenForWriting,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFileWriter(lease.path);
            if (meta.deleted) return error.NotOpenForWriting;
            var total: usize = 0;
            writeParts(backend, meta, lease.path, offset, header, data, splat, &total) catch |err| {
                // A later sector or vector can fail after a prefix became
                // visible. Report those bytes so streaming retries advance.
                if (total == 0) return backend.faultEffect("write", err, errors.mapDiskWriteError(err));
                switch (err) {
                    error.Canceled => backend.io().recancel(),
                    error.NoSpaceLeft, error.WriteError, error.ReadError, error.InvalidRange => {},
                    // Never turn a simulator, recording or crash failure into
                    // an ordinary short write.
                    else => return backend.faultEffect("write", err, errors.mapDiskWriteError(err)),
                }
            };
            if (total != 0) {
                meta.len = @max(meta.len, offset + total);
                meta.mtime = backend.nowTimestamp();
            }
            return total;
        }

        fn writeParts(backend: *Backend, meta: *Backend.FileMeta, path: []const u8, offset: u64, header: []const u8, data: []const []const u8, splat: usize, total: *usize) disk_module.DiskError!void {
            try writePart(backend, meta, path, header, offset, total);
            if (data.len == 0) return;
            for (data[0 .. data.len - 1]) |bytes| try writePart(backend, meta, path, bytes, offset + total.*, total);
            const pattern = data[data.len - 1];
            if (pattern.len == 0) return;
            for (0..splat) |_| try writePart(backend, meta, path, pattern, offset + total.*, total);
        }

        pub fn simFileReadStreaming(
            userdata: ?*anyopaque,
            file: Io.File,
            data: []const []u8,
        ) (Io.Operation.FileReadStreaming.Error || Io.Cancelable)!usize {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return pipe_ops.read(backend, file.handle, data);
            if (backend.connection(file.handle) != null) {
                const count = net_ops.simNetRead(userdata, file.handle, data) catch |err| switch (err) {
                    error.Canceled, error.SystemResources, error.SocketUnconnected, error.ConnectionResetByPeer => |e| return e,
                    else => return error.InputOutput,
                };
                if (count == 0) return error.EndOfStream;
                return count;
            }
            const state = backend.file(file.handle) orelse return error.NotOpenForReading;
            if (state.closed or !state.read) return error.NotOpenForReading;
            if (Backend.fileDirectoryPath(state) != null) return error.IsDir;
            if (backend.fileMeta(state).deleted) return error.NotOpenForReading;

            const open_id = state.open_id;
            backend.lockFilePosition(open_id) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.ProcessKilled => return error.NotOpenForReading,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFilePosition(open_id);
            // The handle may have been closed while this waited its turn.
            const locked_state = backend.file(file.handle) orelse return error.NotOpenForReading;
            if (locked_state.closed) return error.NotOpenForReading;
            const cursor = locked_state.cursor;
            const read_len = simFileReadPositional(userdata, file, data, cursor) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.NotOpenForReading => return error.NotOpenForReading,
                error.AccessDenied => return error.AccessDenied,
                error.SystemResources => return error.SystemResources,
                error.WouldBlock => return error.WouldBlock,
                error.LockViolation => return error.LockViolation,
                error.IsDir => return error.IsDir,
                else => return error.InputOutput,
            };
            if (read_len == 0) return error.EndOfStream;
            // Delete can retire this handle while the positional read is
            // parked on disk latency. Reacquire it instead of retaining a
            // pointer to freed FileState storage across the suspension.
            if (backend.file(file.handle)) |resumed_state| {
                if (!resumed_state.closed) resumed_state.cursor = cursor + read_len;
            }
            return read_len;
        }

        pub fn simFileWriteStreaming(
            userdata: ?*anyopaque,
            file: Io.File,
            header: []const u8,
            data: []const []const u8,
            splat: usize,
        ) (Io.Operation.FileWriteStreaming.Error || Io.Cancelable)!usize {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return pipe_ops.write(backend, file.handle, header, data, splat);
            if (backend.connection(file.handle) != null) {
                return net_ops.simNetWrite(userdata, file.handle, header, data, splat) catch |err| switch (err) {
                    error.Canceled, error.SystemResources => |e| return e,
                    error.SocketUnconnected, error.ConnectionResetByPeer => return error.BrokenPipe,
                    else => return error.InputOutput,
                };
            }
            const state = backend.file(file.handle) orelse return error.NotOpenForWriting;
            if (state.closed or !state.write) return error.NotOpenForWriting;
            if (Backend.fileDirectoryPath(state) != null) return error.NotOpenForWriting;
            if (backend.fileMeta(state).deleted) return error.NotOpenForWriting;

            const open_id = state.open_id;
            backend.lockFilePosition(open_id) catch |err| switch (err) {
                error.OutOfMemory => return error.SystemResources,
                error.ProcessKilled => return error.NotOpenForWriting,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFilePosition(open_id);
            // The handle may have been closed while this waited its turn.
            const locked_state = backend.file(file.handle) orelse return error.NotOpenForWriting;
            if (locked_state.closed) return error.NotOpenForWriting;
            const cursor = locked_state.cursor;
            const write_len = simFileWritePositional(userdata, file, header, data, splat, cursor) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.NotOpenForWriting => return error.NotOpenForWriting,
                error.AccessDenied => return error.AccessDenied,
                error.PermissionDenied => return error.PermissionDenied,
                error.SystemResources => return error.SystemResources,
                error.WouldBlock => return error.WouldBlock,
                error.LockViolation => return error.LockViolation,
                error.NoSpaceLeft => return error.NoSpaceLeft,
                error.FileTooBig => return error.FileTooBig,
                error.DiskQuota => return error.DiskQuota,
                error.DeviceBusy => return error.DeviceBusy,
                error.BrokenPipe => return error.BrokenPipe,
                error.NoDevice => return error.NoDevice,
                error.FileBusy => return error.FileBusy,
                else => return error.InputOutput,
            };
            // The handle may have been retired while the write was parked.
            if (backend.file(file.handle)) |resumed_state| {
                if (!resumed_state.closed) resumed_state.cursor = cursor + write_len;
            }
            return write_len;
        }

        pub fn simFileSeekBy(userdata: ?*anyopaque, file: Io.File, relative_offset: i64) Io.File.SeekError!void {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return error.Unseekable;
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            if (Backend.fileDirectoryPath(state) != null) return error.Unseekable;
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            // A seek waits for a streaming operation in progress, so it
            // applies after that operation's position update.
            const open_id = state.open_id;
            backend.lockFilePosition(open_id) catch |err| switch (err) {
                error.OutOfMemory => return error.Unexpected,
                error.ProcessKilled => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFilePosition(open_id);
            const locked = backend.file(file.handle) orelse return error.AccessDenied;
            if (locked.closed) return error.AccessDenied;
            try seekBy(locked, relative_offset);
        }

        fn seekBy(state: *Backend.FileState, relative_offset: i64) error{Unseekable}!void {
            if (relative_offset < 0) {
                if (relative_offset == std.math.minInt(i64)) return error.Unseekable;
                const distance: u64 = @intCast(-relative_offset);
                if (distance > state.cursor) return error.Unseekable;
                state.cursor -= distance;
                return;
            }

            const distance: u64 = @intCast(relative_offset);
            if (std.math.maxInt(u64) - state.cursor < distance) return error.Unseekable;
            state.cursor += distance;
        }

        pub fn simFileSeekTo(userdata: ?*anyopaque, file: Io.File, absolute_offset: u64) Io.File.SeekError!void {
            const backend = backendFromUserdata(userdata);
            if (backend.pipeEnd(file.handle) != null) return error.Unseekable;
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            if (Backend.fileDirectoryPath(state) != null) return error.Unseekable;
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            const open_id = state.open_id;
            backend.lockFilePosition(open_id) catch |err| switch (err) {
                error.OutOfMemory => return error.Unexpected,
                error.ProcessKilled => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFilePosition(open_id);
            const locked = backend.file(file.handle) orelse return error.AccessDenied;
            if (locked.closed) return error.AccessDenied;
            locked.cursor = absolute_offset;
        }

        // Operations the model does not provide. Each reports what a host
        // without the feature would, never a missing file or a dead network.

        pub fn simDirReadLink(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, buffer: []u8) Io.Dir.ReadLinkError!usize {
            _ = buffer;
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| switch (err) {
                error.FileNotFound => return error.FileNotFound,
                error.AccessDenied => return error.AccessDenied,
                error.SystemResources => return error.SystemResources,
            };
            defer backend.freeOpScratch(path);
            // There are no symbolic links, so an existing path is not one.
            const is_directory = backend.directoryExists(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileSystem,
            };
            if (is_directory) return error.NotLink;
            const index = findOrDiscoverFileMeta(backend, path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.FileSystem,
            };
            return if (index != null) error.NotLink else error.FileNotFound;
        }

        pub fn simDirSymLink(userdata: ?*anyopaque, _: Io.Dir, _: []const u8, _: []const u8, _: Io.Dir.SymLinkFlags) Io.Dir.SymLinkError!void {
            backendFromUserdata(userdata).unmodeled("sym_link");
            // What Linux reports on a filesystem without symbolic links.
            return error.PermissionDenied;
        }

        pub fn simDirHardLink(userdata: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir, _: []const u8, _: Io.Dir.HardLinkOptions) Io.Dir.HardLinkError!void {
            backendFromUserdata(userdata).unmodeled("hard_link");
            return error.OperationUnsupported;
        }

        pub fn simFileHardLink(userdata: ?*anyopaque, _: Io.File, _: Io.Dir, _: []const u8, _: Io.File.HardLinkOptions) Io.File.HardLinkError!void {
            backendFromUserdata(userdata).unmodeled("hard_link");
            return error.OperationUnsupported;
        }

        /// Writes the absolute form of a logical path: the logical root is `/`.
        fn writeRealPath(path: []const u8, buffer: []u8) error{NameTooLong}!usize {
            const relative = if (std.mem.eql(u8, path, ".")) "" else path;
            if (buffer.len < relative.len + 1) return error.NameTooLong;
            buffer[0] = '/';
            @memcpy(buffer[1..][0..relative.len], relative);
            return relative.len + 1;
        }

        pub fn simDirRealPath(userdata: ?*anyopaque, dir: Io.Dir, buffer: []u8) Io.Dir.RealPathError!usize {
            const backend = backendFromUserdata(userdata);
            const path = resolvePath(backend, dir, ".", .directory) catch |err| return err;
            defer backend.freeOpScratch(path);
            return writeRealPath(path, buffer);
        }

        pub fn simDirRealPathFile(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            buffer: []u8,
        ) Io.Dir.RealPathFileError!usize {
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return error.AccessDenied;
            if (sub_path.len == 0) return error.FileNotFound;
            // An absolute path starts at the simulated root, not at the
            // working directory `Io.Dir.cwd()` names inside a program.
            const absolute = sub_path[0] == '/';
            const base = if (absolute) "." else backend.directoryPath(dir) orelse return error.AccessDenied;
            if (!absolute and backend.directoryHandleRemoved(dir)) return error.FileNotFound;

            // A prefix can be longer than the result (e.g. "long/..").
            // Keep it in operation scratch across disk-latency waits.
            const scratch = backend.allocOpScratch(base.len + 1 + sub_path.len) catch return error.SystemResources;
            defer backend.freeOpScratch(scratch);
            var path: std.ArrayList(u8) = .initBuffer(scratch);
            if (!std.mem.eql(u8, base, ".")) path.appendSliceAssumeCapacity(base);

            var components = std.mem.tokenizeScalar(u8, sub_path, '/');
            var component = components.next() orelse "."; // "/" names the root.
            while (true) {
                var require_dir = true;
                if (std.mem.eql(u8, component, "..")) {
                    path.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, path.items, '/') orelse 0);
                } else if (!std.mem.eql(u8, component, ".")) {
                    if (path.items.len != 0) path.appendAssumeCapacity('/');
                    path.appendSliceAssumeCapacity(component);
                    require_dir = components.index < sub_path.len; // Includes a trailing slash.
                }
                const logical_path = if (path.items.len == 0) "." else path.items;
                try checkRealPathEntry(backend, logical_path, require_dir);
                component = components.next() orelse break;
            }
            if (!absolute and backend.directoryHandleRemoved(dir)) return error.FileNotFound;
            return writeRealPath(path.items, buffer);
        }

        fn checkRealPathEntry(backend: *Backend, path: []const u8, require_dir: bool) Io.Dir.RealPathFileError!void {
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => return error.SystemResources,
                error.ProcessKilled => return error.AccessDenied,
            };
            defer backend.releaseFilePathLease(path);
            const is_directory = backend.directoryExists(path) catch |err| switch (err) {
                error.NotDir => false,
                else => return mapRealPathDiskError(err),
            };
            if (is_directory) return;
            _ = backend.disk.stat(.{ .path = path }) catch |err| return mapRealPathDiskError(err);
            if (require_dir) return error.NotDir;
        }

        fn mapRealPathDiskError(err: disk_module.DiskError) Io.Dir.RealPathFileError {
            return switch (err) {
                error.FileNotFound, error.InvalidPath => error.FileNotFound,
                error.NotDir => error.NotDir,
                error.Canceled => error.Canceled,
                error.OutOfMemory => error.SystemResources,
                else => error.InputOutput,
            };
        }

        pub fn simFileRealPath(userdata: ?*anyopaque, file: Io.File, buffer: []u8) Io.File.RealPathError!usize {
            const backend = backendFromUserdata(userdata);
            if (!backend.processIsAlive()) return error.AccessDenied;
            // Unlink and rename-over retire the handle along with the old name.
            const state = backend.file(file.handle) orelse return error.FileNotFound;
            if (state.closed) return error.AccessDenied;
            const path = switch (state.target) {
                .file => path: {
                    const meta = backend.fileMeta(state);
                    if (meta.deleted) return error.FileNotFound;
                    break :path backend.currentFilePath(meta);
                },
                .directory => |directory| path: {
                    if (backend.fileDirectoryRemoved(state)) return error.FileNotFound;
                    break :path directory.path;
                },
            };
            return writeRealPath(path, buffer);
        }

        // Ownership is not modeled and `stat` reports none; an unprivileged
        // process may not give files away.
        pub fn simDirSetOwner(userdata: ?*anyopaque, _: Io.Dir, _: ?Io.File.Uid, _: ?Io.File.Gid) Io.Dir.SetOwnerError!void {
            backendFromUserdata(userdata).unmodeled("set_owner");
            return error.PermissionDenied;
        }

        pub fn simDirSetFileOwner(userdata: ?*anyopaque, _: Io.Dir, _: []const u8, _: ?Io.File.Uid, _: ?Io.File.Gid, _: Io.Dir.SetFileOwnerOptions) Io.Dir.SetFileOwnerError!void {
            backendFromUserdata(userdata).unmodeled("set_owner");
            return error.PermissionDenied;
        }

        pub fn simFileSetOwner(userdata: ?*anyopaque, _: Io.File, _: ?Io.File.Uid, _: ?Io.File.Gid) Io.File.SetOwnerError!void {
            backendFromUserdata(userdata).unmodeled("set_owner");
            return error.PermissionDenied;
        }

        pub fn simFileLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!void {
            const backend = backendFromUserdata(userdata);
            backend.setFileLock(file.handle, lock, false) catch |err| return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.Canceled => error.Canceled,
                error.FileLocksUnsupported => error.FileLocksUnsupported,
                // Blocking needs a scheduler to wait on.
                error.WouldBlock => error.Unexpected,
                // EBADF, including a close that raced a blocked acquisition.
                error.FileClosed => error.Unexpected,
            };
        }

        pub fn simFileTryLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!bool {
            const backend = backendFromUserdata(userdata);
            backend.setFileLock(file.handle, lock, true) catch |err| return switch (err) {
                error.WouldBlock => false,
                error.OutOfMemory => error.SystemResources,
                error.Canceled => error.Canceled,
                error.FileLocksUnsupported => error.FileLocksUnsupported,
                error.FileClosed => error.Unexpected,
            };
            return true;
        }

        pub fn simFileUnlock(userdata: ?*anyopaque, file: Io.File) void {
            const backend = backendFromUserdata(userdata);
            // Releasing never waits or allocates.
            backend.setFileLock(file.handle, .none, true) catch {};
        }

        pub fn simFileDowngradeLock(userdata: ?*anyopaque, file: Io.File) Io.File.DowngradeLockError!void {
            const backend = backendFromUserdata(userdata);
            const state = backend.file(file.handle) orelse return error.Unexpected;
            if (state.closed) return error.Unexpected;
            backend.downgradeFileLock(state);
        }

        pub fn simFileSetTimestamps(userdata: ?*anyopaque, file: Io.File, options: Io.File.SetTimestampsOptions) Io.File.SetTimestampsError!void {
            const backend = backendFromUserdata(userdata);
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            const times = try diskTimes(backend, options.access_timestamp, options.modify_timestamp);
            if (Backend.fileDirectoryPath(state)) |path| {
                if (backend.fileDirectoryRemoved(state)) return;
                backend.disk.setTimes(.{ .path = path, .access_ns = times.access_ns, .modify_ns = times.modify_ns }) catch |err| return backend.faultEffect("set_timestamps", err, errors.mapDiskSetTimesError(err));
                return;
            }
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            var lease = acquireFilePathLease(backend, backend.fileMeta(state)) catch |err| switch (err) {
                error.OutOfMemory => return error.Unexpected,
                error.FileDeleted => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            backend.disk.setTimes(.{ .path = lease.path, .access_ns = times.access_ns, .modify_ns = times.modify_ns }) catch |err| return backend.faultEffect("set_timestamps", err, errors.mapDiskSetTimesError(err));
        }

        pub fn simDirSetTimestamps(
            userdata: ?*anyopaque,
            dir: Io.Dir,
            sub_path: []const u8,
            options: Io.Dir.SetTimestampsOptions,
        ) Io.Dir.SetTimestampsError!void {
            const backend = backendFromUserdata(userdata);
            const times = try diskTimes(backend, options.access_timestamp, options.modify_timestamp);
            if (namesRemovedDirectory(backend, dir, sub_path)) return;
            const path = resolvePath(backend, dir, sub_path, .directory) catch |err| switch (err) {
                error.AccessDenied => return error.AccessDenied,
                // Like the host backend, an invalid or missing path is
                // unexpected here: the error set has no FileNotFound.
                error.FileNotFound, error.SystemResources => return error.Unexpected,
            };
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.Unexpected,
            };
            defer backend.releaseFilePathLease(path);
            backend.disk.setTimes(.{ .path = path, .access_ns = times.access_ns, .modify_ns = times.modify_ns }) catch |err| return backend.faultEffect("set_timestamps", err, errors.mapDiskSetTimesError(err));
        }

        const DiskTimes = struct { access_ns: ?u64, modify_ns: ?u64 };

        /// The disk stores nanoseconds since the epoch, so times before it
        /// cannot be represented and are rejected rather than clamped.
        fn diskTimes(backend: *Backend, access: Io.File.SetTimestamp, modify: Io.File.SetTimestamp) error{Unexpected}!DiskTimes {
            return .{ .access_ns = try diskTime(backend, access), .modify_ns = try diskTime(backend, modify) };
        }

        fn diskTime(backend: *Backend, timestamp: Io.File.SetTimestamp) error{Unexpected}!?u64 {
            const value = switch (timestamp) {
                .unchanged => return null,
                .now => backend.nowTimestamp(),
                .new => |value| value,
            };
            return std.math.cast(u64, value.nanoseconds) orelse error.Unexpected;
        }

        pub fn simFileSync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
            const backend = backendFromUserdata(userdata);
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed) return error.AccessDenied;
            if (Backend.fileDirectoryPath(state)) |path| {
                // Syncing a removed directory must not make its replacement's
                // entries durable.
                if (backend.fileDirectoryRemoved(state)) return;
                backend.disk.syncDir(.{ .path = path }) catch |err| return backend.faultEffect("sync", err, errors.mapDiskSyncError(err));
                return;
            }
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            var lease = acquireFilePathLease(backend, backend.fileMeta(state)) catch |err| switch (err) {
                error.OutOfMemory => return backend.faultEffect("sync", error.OutOfMemory, errors.mapDiskSyncError(error.OutOfMemory)),
                error.FileDeleted => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            backend.disk.sync(.{ .path = lease.path }) catch |err| return backend.faultEffect("sync", err, errors.mapDiskSyncError(err));
        }

        pub fn simFileSetLength(userdata: ?*anyopaque, file: Io.File, new_length: u64) Io.File.SetLengthError!void {
            const backend = backendFromUserdata(userdata);
            const state = backend.file(file.handle) orelse return error.AccessDenied;
            if (state.closed or !state.write) return error.AccessDenied;
            if (Backend.fileDirectoryPath(state) != null) return error.AccessDenied;
            if (backend.fileMeta(state).deleted) return error.AccessDenied;
            const meta = backend.fileMeta(state);
            var lease = acquireFilePathLease(backend, meta) catch |err| switch (err) {
                error.OutOfMemory => return backend.faultEffect("set_length", error.OutOfMemory, errors.mapDiskSetLengthError(error.OutOfMemory)),
                error.FileDeleted => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer lease.deinit();
            backend.lockFileWriter(lease.path) catch |err| switch (err) {
                error.OutOfMemory => return backend.faultEffect("set_length", error.OutOfMemory, errors.mapDiskSetLengthError(error.OutOfMemory)),
                error.ProcessKilled => return error.AccessDenied,
                error.Canceled => return error.Canceled,
            };
            defer backend.unlockFileWriter(lease.path);
            if (meta.deleted) return error.AccessDenied;
            const old_len = meta.len;
            backend.disk.setLength(.{ .path = lease.path, .len = new_length }) catch |err| switch (err) {
                error.FileNotFound => {
                    if (new_length != 0) return error.InputOutput;
                },
                else => return backend.faultEffect("set_length", err, errors.mapDiskSetLengthError(err)),
            };
            meta.len = new_length;
            if (new_length != old_len) meta.mtime = backend.nowTimestamp();
        }

        /// Find the cached metadata for `path`, refreshing or rediscovering
        /// it from the disk authority when needed. A disk crash (modeling a
        /// machine crash that kills the process) marks cached metadata
        /// stale, so surviving files land here on first touch after restart.
        /// Length, timestamps, and permissions are then re-derived from the
        /// disk's record of the inode, which may belong to a different file
        /// than the cached entry if the crash rolled back a delete and
        /// re-create.
        fn findOrDiscoverFileMeta(
            backend: *Backend,
            path: []const u8,
        ) disk_module.DiskError!?usize {
            if (backend.findFileMetaIndex(path)) |index| {
                const meta = backend.fileStore().files.items[index];
                if (!meta.stale) return index;

                const stat_result = backend.disk.stat(.{ .path = path }) catch |err| switch (err) {
                    error.FileNotFound, error.DiskUnavailable => {
                        meta.deleted = true;
                        meta.len = 0;
                        meta.stale = false;
                        return null;
                    },
                    else => return err,
                };
                meta.len = stat_result.size;
                meta.inode = stat_result.inode;
                meta.stale = false;
                backend.refreshFileMeta(meta);
                return index;
            }

            // A crash can roll back an unsynced deletion; if the disk still
            // has the file, revive the tombstone so the resurrected file
            // keeps its pre-crash timestamps.
            if (backend.findStaleDeletedFileMetaIndex(path)) |index| {
                const meta = backend.fileStore().files.items[index];
                const stat_result = backend.disk.stat(.{ .path = path }) catch |err| switch (err) {
                    error.FileNotFound, error.DiskUnavailable => {
                        meta.stale = false;
                        return null;
                    },
                    else => return err,
                };
                meta.deleted = false;
                meta.stale = false;
                meta.len = stat_result.size;
                meta.inode = stat_result.inode;
                backend.refreshFileMeta(meta);
                return index;
            }

            const stat_result = backend.disk.stat(.{ .path = path }) catch |err| switch (err) {
                error.FileNotFound, error.DiskUnavailable => return null,
                else => return err,
            };
            // Stat can suspend; another process may discover this inode first.
            const index = backend.findFileMetaIndex(path) orelse try backend.createFileMeta(path);
            const meta = backend.fileStore().files.items[index];
            meta.len = stat_result.size;
            meta.inode = stat_result.inode;
            backend.refreshFileMeta(meta);
            return index;
        }

        /// Create the file that a bound Unix socket's path names, as `bind`
        /// does, and return its file index. Any existing entry at the path,
        /// a stale socket included, is `AddressInUse`.
        pub fn bindSocketPath(backend: *Backend, sub_path: []const u8) Io.net.UnixAddress.ListenError!usize {
            const path = resolvePath(backend, Io.Dir.cwd(), sub_path, .file) catch |err| return switch (err) {
                error.SystemResources => error.SystemResources,
                error.AccessDenied => error.AccessDenied,
                error.FileNotFound => error.FileNotFound,
            };
            defer backend.freeOpScratch(path);
            backend.reserveFileMutationPaths(path, null) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                else => error.SystemResources,
            };
            defer backend.releaseFileMutationPaths(path, null);
            if (backend.directoryExists(path) catch |err| return mapSocketPathError(err)) return error.AddressInUse;
            try requireSocketParent(backend, path);
            if (findOrDiscoverFileMeta(backend, path) catch |err| return mapSocketPathError(err)) |_| {
                return error.AddressInUse;
            }
            backend.disk.write(.{ .path = path, .offset = 0, .bytes = &.{} }) catch |err| {
                return backend.faultEffect("bind", err, mapSocketPathError(err));
            };
            const index = backend.createFileMeta(path) catch return error.SystemResources;
            const stat_result = backend.disk.stat(.{ .path = path }) catch |err| {
                backend.discardFileMeta(index);
                return backend.faultEffect("bind", err, mapSocketPathError(err));
            };
            const meta = backend.fileStore().files.items[index];
            meta.len = stat_result.size;
            meta.inode = stat_result.inode;
            backend.markSocketInode(stat_result.inode) catch return error.SystemResources;
            return index;
        }

        /// The file index that a Unix socket path names, for `connect`. A
        /// directory names no socket, so connecting to it is refused.
        pub fn socketPathTarget(backend: *Backend, sub_path: []const u8) Io.net.UnixAddress.ConnectError!usize {
            const path = resolvePath(backend, Io.Dir.cwd(), sub_path, .directory) catch |err| return switch (err) {
                error.SystemResources => error.SystemResources,
                error.AccessDenied => error.AccessDenied,
                error.FileNotFound => error.FileNotFound,
            };
            defer backend.freeOpScratch(path);
            backend.acquireFilePathLease(path) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                else => error.SystemResources,
            };
            defer backend.releaseFilePathLease(path);
            if (backend.directoryExists(path) catch |err| return mapSocketPathError(err)) return error.ConnectionRefused;
            try requireSocketParent(backend, path);
            return (findOrDiscoverFileMeta(backend, path) catch |err| return mapSocketPathError(err)) orelse
                error.FileNotFound;
        }

        /// A missing parent is `FileNotFound`; a file in its place is `NotDir`.
        fn requireSocketParent(backend: *Backend, path: []const u8) error{ FileNotFound, NotDir, Canceled, SystemResources, Unexpected }!void {
            const parent = std.fs.path.dirname(path) orelse return;
            if (std.mem.eql(u8, parent, ".")) return;
            if (backend.directoryExists(parent) catch |err| return mapSocketPathError(err)) return;
            const file = findOrDiscoverFileMeta(backend, parent) catch |err| return mapSocketPathError(err);
            return if (file != null) error.NotDir else error.FileNotFound;
        }

        fn mapSocketPathError(err: disk_module.DiskError) error{ FileNotFound, NotDir, Canceled, SystemResources, Unexpected } {
            return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.Canceled => error.Canceled,
                error.FileNotFound => error.FileNotFound,
                error.NotDir => error.NotDir,
                else => error.Unexpected,
            };
        }

        fn requireParentDirectory(backend: *Backend, path: []const u8) Io.File.OpenError!void {
            const parent = std.fs.path.dirname(path) orelse ".";
            if (std.mem.eql(u8, parent, ".")) return;
            if (!(backend.directoryExists(parent) catch |err| return backend.faultEffect("open", err, mapDiskOpenError(err)))) {
                return error.FileNotFound;
            }
        }

        fn mapCreateDirError(err: disk_module.DiskError) Io.Dir.CreateDirError {
            return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.Canceled => error.Canceled,
                error.PathAlreadyExists => error.PathAlreadyExists,
                error.FileNotFound => error.FileNotFound,
                error.NotDir => error.NotDir,
                else => error.Unexpected,
            };
        }

        fn mapDiskOpenError(err: disk_module.DiskError) Io.File.OpenError {
            return switch (err) {
                error.OutOfMemory => error.SystemResources,
                error.Canceled => error.Canceled,
                error.FileNotFound => error.FileNotFound,
                error.NotDir => error.NotDir,
                error.IsDir => error.IsDir,
                else => error.Unexpected,
            };
        }

        fn writePart(
            backend: *Backend,
            meta: *Backend.FileMeta,
            path: []const u8,
            bytes: []const u8,
            cursor: u64,
            total: *usize,
        ) disk_module.DiskError!void {
            if (bytes.len == 0) return;
            const len_u64: u64 = @intCast(bytes.len);
            if (std.math.maxInt(u64) - cursor < len_u64) return error.InvalidRange;
            if (cursor > meta.len) {
                // The gap fill checks room for the payload too, so a write
                // that cannot fit leaves no zeros behind.
                try zeroDiskBytes(backend, path, meta.len, cursor - meta.len, cursor + len_u64);
            }
            const logical_len = @max(meta.len, cursor + len_u64);
            try writeDiskBytes(backend, path, bytes, cursor, logical_len, null, total);
            meta.len = logical_len;
        }

        fn snapshotFilePath(
            backend: *Backend,
            meta: *const Backend.FileMeta,
        ) std.mem.Allocator.Error![]u8 {
            const path = try backend.allocOpScratch(backend.currentFilePath(meta).len);
            @memcpy(path, backend.currentFilePath(meta));
            return path;
        }

        const FilePathLease = struct {
            backend: *Backend,
            path: []u8,

            fn deinit(lease: *FilePathLease) void {
                lease.backend.releaseFilePathLease(lease.path);
                lease.backend.freeOpScratch(lease.path);
                lease.* = undefined;
            }
        };

        const FilePathReservation = struct {
            backend: *Backend,
            path: []u8,

            fn deinit(reservation: *FilePathReservation) void {
                reservation.backend.releaseFileMutationPaths(reservation.path, null);
                reservation.backend.freeOpScratch(reservation.path);
                reservation.* = undefined;
            }
        };

        fn acquireFilePathLease(
            backend: *Backend,
            meta: *const Backend.FileMeta,
        ) (std.mem.Allocator.Error || error{ FileDeleted, Canceled })!FilePathLease {
            while (true) {
                if (!backend.processIsAlive() or meta.deleted) return error.FileDeleted;
                const path = try snapshotFilePath(backend, meta);
                backend.acquireFilePathLease(path) catch |err| {
                    backend.freeOpScratch(path);
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.ProcessKilled => error.FileDeleted,
                        error.Canceled => error.Canceled,
                    };
                };
                if (!backend.processIsAlive() or meta.deleted) {
                    backend.releaseFilePathLease(path);
                    backend.freeOpScratch(path);
                    return error.FileDeleted;
                }
                if (std.mem.eql(u8, path, backend.currentFilePath(meta))) return .{
                    .backend = backend,
                    .path = path,
                };
                backend.releaseFilePathLease(path);
                backend.freeOpScratch(path);
            }
        }

        fn acquireFilePathReservation(
            backend: *Backend,
            meta: *const Backend.FileMeta,
        ) (std.mem.Allocator.Error || error{ FileDeleted, Canceled })!FilePathReservation {
            while (true) {
                if (!backend.processIsAlive() or meta.deleted) return error.FileDeleted;
                const path = try snapshotFilePath(backend, meta);
                backend.reserveFileMutationPaths(path, null) catch |err| {
                    backend.freeOpScratch(path);
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.ProcessKilled => error.FileDeleted,
                        error.Canceled => error.Canceled,
                    };
                };
                if (!backend.processIsAlive() or meta.deleted) {
                    backend.releaseFileMutationPaths(path, null);
                    backend.freeOpScratch(path);
                    return error.FileDeleted;
                }
                if (std.mem.eql(u8, path, backend.currentFilePath(meta))) return .{
                    .backend = backend,
                    .path = path,
                };
                backend.releaseFileMutationPaths(path, null);
                backend.freeOpScratch(path);
            }
        }

        fn readDiskBytes(
            backend: *Backend,
            path: []const u8,
            dest: []u8,
            offset: u64,
        ) disk_module.DiskError!void {
            if (dest.len == 0) return;
            const sector_size = try sectorSizeUsize(backend);
            const sector = try backend.allocOpScratch(sector_size);
            defer backend.freeOpScratch(sector);

            var remaining = dest;
            var cursor = offset;
            while (remaining.len > 0) {
                const sector_offset_u64 = cursor % backend.sector_size;
                const sector_offset: usize = @intCast(sector_offset_u64);
                const sector_start = cursor - sector_offset_u64;
                const copy_len = @min(remaining.len, sector_size - sector_offset);

                try backend.disk.read(.{
                    .path = path,
                    .offset = sector_start,
                    .buffer = sector,
                });
                @memcpy(remaining[0..copy_len], sector[sector_offset..][0..copy_len]);

                remaining = remaining[copy_len..];
                cursor += copy_len;
            }
        }

        fn writeDiskBytes(
            backend: *Backend,
            path: []const u8,
            src: []const u8,
            offset: u64,
            logical_len: u64,
            reserve_len: ?u64,
            progress: ?*usize,
        ) disk_module.DiskError!void {
            if (src.len == 0) return;
            const sector_size = try sectorSizeUsize(backend);
            if (offset % backend.sector_size == 0 and src.len % sector_size == 0) {
                try backend.disk.write(.{
                    .path = path,
                    .offset = offset,
                    .bytes = src,
                    .logical_len = logical_len,
                    .reserve_len = reserve_len,
                });
                if (progress) |n| n.* += src.len;
                return;
            }
            const sector = try backend.allocOpScratch(sector_size);
            defer backend.freeOpScratch(sector);

            var remaining = src;
            var cursor = offset;
            while (remaining.len > 0) {
                const sector_offset_u64 = cursor % backend.sector_size;
                const sector_offset: usize = @intCast(sector_offset_u64);
                const sector_start = cursor - sector_offset_u64;
                const copy_len = @min(remaining.len, sector_size - sector_offset);

                if (sector_offset == 0 and copy_len == sector_size) {
                    @memcpy(sector, remaining[0..copy_len]);
                } else {
                    try backend.disk.read(.{
                        .path = path,
                        .offset = sector_start,
                        .buffer = sector,
                        .internal = true,
                    });
                    @memcpy(sector[sector_offset..][0..copy_len], remaining[0..copy_len]);
                }
                const sector_logical_len = @min(
                    logical_len,
                    cursor + @as(u64, @intCast(copy_len)),
                );
                try backend.disk.write(.{
                    .path = path,
                    .offset = sector_start,
                    .bytes = sector,
                    .logical_len = sector_logical_len,
                    .reserve_len = reserve_len,
                });
                if (progress) |n| n.* += copy_len;

                remaining = remaining[copy_len..];
                cursor += copy_len;
            }
        }

        fn zeroDiskBytes(
            backend: *Backend,
            path: []const u8,
            offset: u64,
            len: u64,
            reserve_len: u64,
        ) disk_module.DiskError!void {
            if (len == 0) return;
            const sector_size = try sectorSizeUsize(backend);
            const zeros = try backend.allocOpScratch(sector_size);
            defer backend.freeOpScratch(zeros);
            @memset(zeros, 0);

            var remaining = len;
            var cursor = offset;
            if (std.math.maxInt(u64) - offset < len) return error.InvalidRange;
            const logical_len = offset + len;
            while (remaining > 0) {
                const write_len: usize = @intCast(@min(remaining, @as(u64, @intCast(zeros.len))));
                try writeDiskBytes(
                    backend,
                    path,
                    zeros[0..write_len],
                    cursor,
                    logical_len,
                    reserve_len,
                    null,
                );
                cursor += write_len;
                remaining -= write_len;
            }
        }

        fn sectorSizeUsize(backend: *const Backend) disk_module.DiskError!usize {
            if (backend.sector_size == 0) return error.InvalidAlignment;
            if (backend.sector_size > std.math.maxInt(usize)) return error.InvalidRange;
            return @intCast(backend.sector_size);
        }
    };
}
