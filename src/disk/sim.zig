//! Deterministic in-memory disk implementation and its behavioral tests.

const std = @import("std");

const clock_module = @import("../clock.zig");
const env_module = @import("../env.zig");
const model = @import("model.zig");
const world_module = @import("../world.zig");
const World = world_module.World;
const traceField = world_module.traceField;

const Disk = model.Disk;
const DiskControl = @import("control.zig").DiskControl;
const DiskCrash = model.DiskCrash;
const DiskError = model.DiskError;
const DiskFaultOptions = model.DiskFaultOptions;
const DiskLatencyRuntime = model.DiskLatencyRuntime;
const DiskOptions = model.DiskOptions;
const DiskRead = model.DiskRead;
const DiskRestart = model.DiskRestart;
const DiskSync = model.DiskSync;
const DiskSyncDir = model.DiskSyncDir;
const DiskWrite = model.DiskWrite;
const validateByteRange = model.validateByteRange;
const validateLogicalPath = model.validateLogicalPath;

/// Deterministic simulated disk: an in-memory sector store with seeded
/// latency, probabilistic faults, and crash/recovery semantics over pending
/// writes and metadata. Built by `World.simulate`; harnesses drive it
/// through `sim.control.disk`.
pub const SimDisk = struct {
    const Self = @This();
    const ResolvedOptions = struct {
        sector_size: u64,
        min_latency_ns: clock_module.Duration,
        latency_jitter_ns: clock_module.Duration,
    };

    pub const Read = DiskRead;
    pub const Write = DiskWrite;
    pub const Sync = DiskSync;
    pub const SyncDir = DiskSyncDir;
    pub const Crash = DiskCrash;
    pub const Restart = DiskRestart;

    const FileId = u64;
    const DirId = u64;

    const File = struct {
        id: FileId,
        inode: u64,
        path: []u8,
        len: u64 = 0,
        mtime_ns: u64 = 0,
        atime_ns: u64 = 0,
        /// Null keeps the default mode.
        mode: ?u32 = null,
        metadata_durable: bool = true,
        sectors: std.ArrayList(Sector) = .empty,

        fn deinit(self: *File, allocator: std.mem.Allocator) void {
            allocator.free(self.path);
            for (self.sectors.items) |*sector| sector.deinit(allocator);
            self.sectors.deinit(allocator);
            self.* = undefined;
        }
    };

    /// While unlink or replacement can still roll back, its undo record
    /// owns the file. Once durable, only open descriptions need its media.
    const OpenInode = struct {
        count: usize = 0,
        detached: ?File = null,
    };

    const Sector = struct {
        index: u64,
        bytes: []u8,
        corrupt: bool = false,
        /// Next operation id when the sector was corrupted. Only a later
        /// write of the whole sector replaces the damaged media.
        corrupt_at_op: u64 = 0,

        fn deinit(self: *Sector, allocator: std.mem.Allocator) void {
            allocator.free(self.bytes);
            self.* = undefined;
        }
    };

    const Directory = struct {
        id: DirId,
        path: []u8,
        mtime_ns: u64,
        atime_ns: u64 = 0,
        mode: ?u32 = null,
        metadata_durable: bool = true,

        fn deinit(self: *Directory, allocator: std.mem.Allocator) void {
            allocator.free(self.path);
            self.* = undefined;
        }
    };

    /// One unsynced data operation, attached to the file identity it was
    /// issued against rather than to a path. Rename and delete move or hide
    /// the name; the data stays pending until that identity is synced, or
    /// until a crash resolves it.
    const PendingWrite = struct {
        op_id: u64,
        file_id: FileId,
        /// The path at operation time, used for trace and fault labels.
        path: []u8,
        op: Op,

        const Op = union(enum) {
            write: struct {
                offset: u64,
                bytes: []u8,
                logical_len: ?u64,
            },
            set_length: u64,
        };

        fn deinit(self: *PendingWrite, allocator: std.mem.Allocator) void {
            allocator.free(self.path);
            switch (self.op) {
                .write => |write_op| allocator.free(write_op.bytes),
                .set_length => {},
            }
            self.* = undefined;
        }

        /// The logical length after applying this operation to `len`.
        fn lengthAfter(self: *const PendingWrite, len: u64) u64 {
            return switch (self.op) {
                .write => |write_op| @max(len, write_op.logical_len orelse
                    (endOffset(write_op.offset, write_op.bytes.len) catch std.math.maxInt(u64))),
                .set_length => |new_len| new_len,
            };
        }
    };

    const PendingMetadata = struct {
        op_id: u64,
        dir: []u8,
        other_dir: ?[]u8 = null,
        dir_synced: bool = false,
        other_dir_synced: bool = false,
        kind: Kind,

        const Kind = union(enum) {
            create: FileId,
            create_dir: DirId,
            delete: ?File,
            /// The removed directory, owned until a crash restores it.
            delete_dir: ?Directory,
            rename: RenameUndo,
        };

        const RenameUndo = struct {
            file_id: FileId,
            old_path: ?[]u8,
            replaced: ?File = null,

            fn deinit(self: *RenameUndo, allocator: std.mem.Allocator) void {
                if (self.old_path) |path| allocator.free(path);
                if (self.replaced) |*file| file.deinit(allocator);
                self.* = undefined;
            }
        };

        fn removedFile(self: *PendingMetadata) ?*?File {
            return switch (self.kind) {
                .delete => &self.kind.delete,
                .rename => &self.kind.rename.replaced,
                else => null,
            };
        }

        fn deinit(self: *PendingMetadata, allocator: std.mem.Allocator) void {
            allocator.free(self.dir);
            if (self.other_dir) |dir| allocator.free(dir);
            switch (self.kind) {
                .create, .create_dir => {},
                .delete => |*file| if (file.*) |*owned| owned.deinit(allocator),
                .delete_dir => |*directory| if (directory.*) |*owned| owned.deinit(allocator),
                .rename => |*undo| undo.deinit(allocator),
            }
            self.* = undefined;
        }
    };

    const CrashStage = struct {
        const FileChange = struct {
            id: FileId,
            existed: bool,
            file: ?File,
        };

        const DirectoryChange = struct {
            id: DirId,
            existed: bool,
            directory: ?Directory,
        };

        disk: *Self,
        file_changes: std.ArrayList(FileChange) = .empty,
        directory_changes: std.ArrayList(DirectoryChange) = .empty,
        pending_metadata: std.ArrayList(PendingMetadata) = .empty,
        kept_file_ids: std.AutoHashMapUnmanaged(FileId, void) = .empty,
        /// Paths of directory removals this crash keeps. Borrowed from their
        /// pending records, which outlive metadata resolution.
        kept_removed_dirs: std.ArrayList([]const u8) = .empty,
        next_file_id: FileId,
        next_file_inode: u64,
        next_dir_id: DirId,

        fn init(sim_disk: *Self) DiskError!CrashStage {
            var stage: CrashStage = .{
                .disk = sim_disk,
                .next_file_id = sim_disk.next_file_id,
                .next_file_inode = sim_disk.next_file_inode,
                .next_dir_id = sim_disk.next_dir_id,
            };
            errdefer stage.deinit();

            for (sim_disk.pending_metadata.items) |*pending| {
                var cloned = try sim_disk.clonePendingMetadata(pending);
                errdefer cloned.deinit(sim_disk.world.allocator);
                try stage.pending_metadata.append(sim_disk.world.allocator, cloned);
            }
            return stage;
        }

        fn deinit(self: *CrashStage) void {
            for (self.file_changes.items) |*change| {
                if (change.file) |*file| file.deinit(self.disk.world.allocator);
            }
            self.file_changes.deinit(self.disk.world.allocator);
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| directory.deinit(self.disk.world.allocator);
            }
            self.directory_changes.deinit(self.disk.world.allocator);
            self.clearPendingMetadata();
            self.pending_metadata.deinit(self.disk.world.allocator);
            self.kept_file_ids.deinit(self.disk.world.allocator);
            self.kept_removed_dirs.deinit(self.disk.world.allocator);
            self.* = undefined;
        }

        fn findFileChange(self: *CrashStage, id: FileId) ?*FileChange {
            for (self.file_changes.items) |*change| {
                if (change.id == id) return change;
            }
            return null;
        }

        fn findDirectoryChange(self: *CrashStage, id: DirId) ?*DirectoryChange {
            for (self.directory_changes.items) |*change| {
                if (change.id == id) return change;
            }
            return null;
        }

        fn findFileById(self: *CrashStage, id: FileId) ?*File {
            if (self.findFileChange(id)) |change| {
                if (change.file) |*file| return file;
                return null;
            }
            return self.disk.findFileById(id);
        }

        fn findFileId(self: *CrashStage, path: []const u8) ?FileId {
            for (self.file_changes.items) |*change| {
                if (change.file) |*file| {
                    if (std.mem.eql(u8, file.path, path)) return file.id;
                }
            }
            for (self.disk.files.items) |*file| {
                if (self.findFileChange(file.id) != null) continue;
                if (std.mem.eql(u8, file.path, path)) return file.id;
            }
            return null;
        }

        fn findDirectoryId(self: *CrashStage, path: []const u8) ?DirId {
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| {
                    if (std.mem.eql(u8, directory.path, path)) return directory.id;
                }
            }
            for (self.disk.directories.items) |*directory| {
                if (self.findDirectoryChange(directory.id) != null) continue;
                if (std.mem.eql(u8, directory.path, path)) return directory.id;
            }
            return null;
        }

        fn findDirectoryById(self: *CrashStage, id: DirId) ?*Directory {
            if (self.findDirectoryChange(id)) |change| {
                if (change.directory) |*directory| return directory;
                return null;
            }
            const index = self.disk.findDirectoryIndexById(id) orelse return null;
            return &self.disk.directories.items[index];
        }

        fn mutableFileById(self: *CrashStage, id: FileId) DiskError!?*File {
            if (self.findFileChange(id)) |change| {
                if (change.file) |*file| return file;
                return null;
            }
            const source = self.disk.findFileById(id) orelse return null;
            var cloned = try self.disk.cloneFile(source);
            errdefer cloned.deinit(self.disk.world.allocator);
            try self.file_changes.append(self.disk.world.allocator, .{
                .id = id,
                .existed = true,
                .file = cloned,
            });
            return &self.file_changes.items[self.file_changes.items.len - 1].file.?;
        }

        fn mutableDirectoryById(self: *CrashStage, id: DirId) DiskError!?*Directory {
            if (self.findDirectoryChange(id)) |change| {
                if (change.directory) |*directory| return directory;
                return null;
            }
            const index = self.disk.findDirectoryIndexById(id) orelse return null;
            const source = &self.disk.directories.items[index];
            const path = try self.disk.world.allocator.dupe(u8, source.path);
            errdefer self.disk.world.allocator.free(path);
            try self.directory_changes.append(self.disk.world.allocator, .{
                .id = id,
                .existed = true,
                .directory = .{
                    .id = id,
                    .path = path,
                    .mtime_ns = source.mtime_ns,
                    .atime_ns = source.atime_ns,
                    .mode = source.mode,
                    .metadata_durable = source.metadata_durable,
                },
            });
            return &self.directory_changes.items[self.directory_changes.items.len - 1].directory.?;
        }

        /// Apply a surviving data operation to its identity's staged media.
        /// The caller has already checked that the identity survived
        /// metadata resolution.
        fn applyFullWrite(self: *CrashStage, pending: *const PendingWrite) DiskError!void {
            const file = (try self.mutableFileById(pending.file_id)) orelse unreachable;
            try self.disk.applyPendingToFile(file, pending);
        }

        /// Land the first `torn_len` bytes, a whole number of sectors
        /// chosen when the crash rolled this write torn.
        fn applyTornWrite(self: *CrashStage, pending: *const PendingWrite, torn_len: usize) DiskError!void {
            const write_op = pending.op.write;
            if (torn_len == 0) return;

            const file = (try self.mutableFileById(pending.file_id)) orelse unreachable;
            try self.disk.writeBytes(file, pending.op_id, write_op.offset, write_op.bytes[0..torn_len]);
            const torn_end = try endOffset(write_op.offset, torn_len);
            const logical_end = if (write_op.logical_len) |logical_len|
                @min(logical_len, torn_end)
            else
                torn_end;
            file.len = @max(file.len, logical_end);
        }

        fn markMetadataDurable(self: *CrashStage, pending: *const PendingMetadata) DiskError!void {
            switch (pending.kind) {
                .create => |id| {
                    if (try self.mutableFileById(id)) |file| {
                        try self.kept_file_ids.put(self.disk.world.allocator, id, {});
                        file.metadata_durable = true;
                    }
                },
                .create_dir => |id| {
                    if (try self.mutableDirectoryById(id)) |directory| {
                        directory.metadata_durable = true;
                    }
                },
                .delete => {},
                .delete_dir => |removed| {
                    if (removed) |*directory| try self.kept_removed_dirs.append(self.disk.world.allocator, directory.path);
                },
                .rename => |rename_undo| {
                    if (try self.mutableFileById(rename_undo.file_id)) |file| {
                        try self.kept_file_ids.put(self.disk.world.allocator, rename_undo.file_id, {});
                        file.metadata_durable = true;
                    }
                },
            }
        }

        fn deleteFileById(self: *CrashStage, id: FileId) DiskError!void {
            if (self.findFileChange(id)) |change| {
                if (change.file) |*file| file.deinit(self.disk.world.allocator);
                change.file = null;
                return;
            }
            if (self.disk.findFileById(id) == null) return;
            try self.file_changes.append(self.disk.world.allocator, .{
                .id = id,
                .existed = true,
                .file = null,
            });
        }

        fn deleteDirectoryById(self: *CrashStage, id: DirId) DiskError!void {
            if (self.findDirectoryChange(id)) |change| {
                if (change.directory) |*directory| directory.deinit(self.disk.world.allocator);
                change.directory = null;
                return;
            }
            if (self.disk.findDirectoryIndexById(id) == null) return;
            try self.directory_changes.append(self.disk.world.allocator, .{
                .id = id,
                .existed = true,
                .directory = null,
            });
        }

        fn pathOccupiedByDifferentEntry(
            self: *CrashStage,
            path: []const u8,
            file_id: FileId,
        ) bool {
            for (self.file_changes.items) |*change| {
                if (change.file) |*file| {
                    if (file.id != file_id and std.mem.eql(u8, file.path, path)) return true;
                }
            }
            if (self.disk.findFile(path)) |file| {
                if (file.id != file_id and self.findFileChange(file.id) == null) return true;
            }
            return self.pathOccupiedByDirectory(path);
        }

        fn pathOccupiedByDirectory(self: *CrashStage, path: []const u8) bool {
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| {
                    if (std.mem.eql(u8, directory.path, path)) return true;
                }
            }
            if (self.disk.findDirectory(path)) |directory| {
                return self.findDirectoryChange(directory.id) == null;
            }
            return false;
        }

        fn directoryPathOccupiedByDifferentEntry(
            self: *CrashStage,
            path: []const u8,
            directory_id: DirId,
        ) bool {
            if (self.findFileId(path) != null) return true;
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| {
                    if (directory.id != directory_id and std.mem.eql(u8, directory.path, path)) return true;
                }
            }
            if (self.disk.findDirectory(path)) |directory| {
                if (directory.id != directory_id and self.findDirectoryChange(directory.id) == null) return true;
            }
            return false;
        }

        /// Metadata is resolved newest-to-oldest. If rolling back an older
        /// delete or replacement would collide with a later surviving entry,
        /// the later entry wins and the owned snapshot stays with its pending
        /// record for normal teardown.
        fn restoreFile(self: *CrashStage, file: File) DiskError!bool {
            if (self.pathOccupiedByDifferentEntry(file.path, file.id)) return false;
            if (self.underKeptRemoval(file.path)) return false;
            if (self.findFileChange(file.id)) |change| {
                std.debug.assert(change.file == null);
                change.file = file;
                return true;
            }
            try self.file_changes.append(self.disk.world.allocator, .{
                .id = file.id,
                .existed = self.disk.findFileById(file.id) != null,
                .file = file,
            });
            return true;
        }

        /// A directory can only be removed once empty, so a kept removal
        /// keeps the deletes it depended on: nothing is restored below a
        /// directory this crash keeps removed, even if it was created again.
        /// Parent directories are otherwise implicit, so their absence alone
        /// does not block a restore.
        fn underKeptRemoval(self: *const CrashStage, path: []const u8) bool {
            for (self.kept_removed_dirs.items) |removed| {
                if (isDescendant(removed, path)) return true;
            }
            return false;
        }

        fn restoreDirectory(self: *CrashStage, directory: Directory) DiskError!bool {
            if (self.directoryPathOccupiedByDifferentEntry(directory.path, directory.id)) return false;
            if (self.underKeptRemoval(directory.path)) return false;
            if (self.findDirectoryChange(directory.id)) |change| {
                std.debug.assert(change.directory == null);
                change.directory = directory;
                return true;
            }
            try self.directory_changes.append(self.disk.world.allocator, .{
                .id = directory.id,
                .existed = self.disk.findDirectoryIndexById(directory.id) != null,
                .directory = directory,
            });
            return true;
        }

        /// A durable descendant or newer kept outcome causally requires this
        /// directory. Changed entries are checked first; unchanged durable
        /// media is then read directly without a whole-namespace clone.
        fn directoryHasDurableDescendant(
            self: *CrashStage,
            path: []const u8,
        ) bool {
            for (self.file_changes.items) |*change| {
                if (change.file) |*file| {
                    if (file.metadata_durable and isDescendant(path, file.path)) return true;
                }
            }
            for (self.disk.files.items) |*file| {
                if (!file.metadata_durable or !isDescendant(path, file.path)) continue;
                if (self.findFileChange(file.id) == null) return true;
            }
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| {
                    if (directory.metadata_durable and isDescendant(path, directory.path)) return true;
                }
            }
            for (self.disk.directories.items) |*directory| {
                if (!directory.metadata_durable or !isDescendant(path, directory.path)) continue;
                if (self.findDirectoryChange(directory.id) == null) return true;
            }
            return false;
        }

        fn rollbackPendingMetadata(self: *CrashStage, pending: *PendingMetadata) DiskError!void {
            switch (pending.kind) {
                .create => |id| {
                    // A surviving rename of this same identity causally
                    // depends on its creation, so an older lost create cannot
                    // erase the newer kept destination.
                    if (!self.kept_file_ids.contains(id)) try self.deleteFileById(id);
                },
                .create_dir => |id| {
                    if (self.findDirectoryById(id)) |directory| {
                        if (self.directoryHasDurableDescendant(directory.path)) {
                            const kept_directory = (try self.mutableDirectoryById(id)) orelse unreachable;
                            kept_directory.metadata_durable = true;
                            return;
                        }
                        // Descendant metadata is newer than its parent create
                        // and has already been resolved. With no surviving
                        // durable descendant, only this directory remains to
                        // be removed; rescanning and deleting its full subtree
                        // would both erase durable truth and make a batch of
                        // lost creates cubic.
                        try self.deleteDirectoryById(id);
                    }
                },
                .delete => |*deleted| {
                    if (deleted.*) |file| {
                        if (try self.restoreFile(file)) deleted.* = null;
                    }
                },
                .delete_dir => |*deleted| {
                    if (deleted.*) |directory| {
                        if (try self.restoreDirectory(directory)) deleted.* = null;
                    }
                },
                .rename => |*rename_undo| {
                    if (!self.kept_file_ids.contains(rename_undo.file_id)) {
                        if (rename_undo.old_path) |old_path| {
                            if (self.underKeptRemoval(old_path)) {
                                // The source directory stays removed, so the
                                // rename is kept along with what it required.
                                if (try self.mutableFileById(rename_undo.file_id)) |file| {
                                    try self.kept_file_ids.put(self.disk.world.allocator, rename_undo.file_id, {});
                                    file.metadata_durable = true;
                                }
                            } else if (self.pathOccupiedByDifferentEntry(old_path, rename_undo.file_id)) {
                                // A later surviving create owns the old source
                                // name, so the older renamed incarnation cannot
                                // also move back into that namespace slot.
                                try self.deleteFileById(rename_undo.file_id);
                            } else if (try self.mutableFileById(rename_undo.file_id)) |file| {
                                self.disk.world.allocator.free(file.path);
                                file.path = old_path;
                                rename_undo.old_path = null;
                            }
                        }
                    }
                    if (rename_undo.replaced) |file| {
                        if (try self.restoreFile(file)) rename_undo.replaced = null;
                    }
                },
            }
        }

        /// The live disk starts unique, and every staged path mutation checks
        /// its destination before publication. Revalidate only changed
        /// entries here so a clean crash is O(1), while invariant violations
        /// remain runtime errors even when checked-build assertions are off.
        fn validateChangedPaths(self: *CrashStage) DiskError!void {
            for (self.file_changes.items) |*change| {
                if (change.file) |*file| {
                    if (self.pathOccupiedByDifferentEntry(file.path, file.id)) {
                        return error.PathAlreadyExists;
                    }
                }
            }
            for (self.directory_changes.items) |*change| {
                if (change.directory) |*directory| {
                    if (self.directoryPathOccupiedByDifferentEntry(directory.path, directory.id)) {
                        return error.PathAlreadyExists;
                    }
                }
            }
        }

        fn clearPendingMetadata(self: *CrashStage) void {
            for (self.pending_metadata.items) |*pending| pending.deinit(self.disk.world.allocator);
            self.pending_metadata.clearRetainingCapacity();
        }

        fn prepareCommit(self: *CrashStage) DiskError!void {
            var new_files: usize = 0;
            for (self.file_changes.items) |change| {
                if (!change.existed and change.file != null) new_files += 1;
            }
            var new_directories: usize = 0;
            for (self.directory_changes.items) |change| {
                if (!change.existed and change.directory != null) new_directories += 1;
            }
            try self.disk.files.ensureUnusedCapacity(self.disk.world.allocator, new_files);
            try self.disk.directories.ensureUnusedCapacity(self.disk.world.allocator, new_directories);
        }

        fn commit(self: *CrashStage) void {
            for (self.file_changes.items) |*change| {
                if (change.existed) {
                    const index = self.disk.findFileIndexById(change.id) orelse unreachable;
                    if (change.file) |file| {
                        var old = self.disk.files.items[index];
                        self.disk.files.items[index] = file;
                        change.file = null;
                        old.deinit(self.disk.world.allocator);
                    } else {
                        var old = self.disk.files.orderedRemove(index);
                        old.deinit(self.disk.world.allocator);
                    }
                } else if (change.file) |file| {
                    self.disk.files.appendAssumeCapacity(file);
                    change.file = null;
                }
            }
            for (self.directory_changes.items) |*change| {
                if (change.existed) {
                    const index = self.disk.findDirectoryIndexById(change.id) orelse unreachable;
                    if (change.directory) |directory| {
                        var old = self.disk.directories.items[index];
                        self.disk.directories.items[index] = directory;
                        change.directory = null;
                        old.deinit(self.disk.world.allocator);
                    } else {
                        var old = self.disk.directories.orderedRemove(index);
                        old.deinit(self.disk.world.allocator);
                    }
                } else if (change.directory) |directory| {
                    self.disk.directories.appendAssumeCapacity(directory);
                    change.directory = null;
                }
            }
            self.disk.next_file_id = self.next_file_id;
            self.disk.next_file_inode = self.next_file_inode;
            self.disk.next_dir_id = self.next_dir_id;
        }
    };

    /// Two-phase hook coordinated with a crash landing. A disk crash models
    /// a machine crash, which also kills the process; layers caching
    /// disk-derived state (such as the `std.Io` file backend) register here.
    /// `prepare` publishes any fallible observer trace before the disk
    /// transition; `commit` then invalidates caches and open handles without
    /// failure.
    pub const CrashObserver = struct {
        ptr: *anyopaque,
        prepare: *const fn (*anyopaque) DiskError!void,
        commit: *const fn (*anyopaque) void,
    };

    world: *World,
    options: ResolvedOptions,
    faults: DiskFaultOptions = .{},
    files: std.ArrayList(File) = .empty,
    open_inodes: std.AutoHashMapUnmanaged(u64, OpenInode) = .empty,
    directories: std.ArrayList(Directory) = .empty,
    pending_writes: std.ArrayList(PendingWrite) = .empty,
    pending_metadata: std.ArrayList(PendingMetadata) = .empty,
    next_op_id: u64 = 0,
    next_file_id: FileId = 1,
    next_file_inode: u64 = 2,
    next_dir_id: DirId = 1,
    crashed: bool = false,
    /// Remaining data/metadata operations before an armed structural crash
    /// fires. Armed by `control.disk.crashAfterOps`; the crash triggers at
    /// the operation boundary, before the first operation past the budget
    /// does any work. Any crash disarms it.
    armed_crash_budget: ?u64 = null,
    armed_crash_trigger: ?*DiskControl.CrashTrigger = null,
    root_mtime_ns: u64 = 0,
    root_atime_ns: u64 = 0,
    root_mode: ?u32 = null,
    crash_observer: ?CrashObserver = null,
    latency_runtime: ?DiskLatencyRuntime = null,
    domain: ?Domain = null,

    /// One storage domain among several: its id (the lowest host in it) and
    /// a mask of its hosts. Disk events then carry `domain=<id>`.
    pub const Domain = struct {
        id: u16,
        hosts: u64,
    };

    fn timestamp(self: *const Self) u64 {
        return self.world.storageTimestamp(if (self.domain) |domain| domain.id else null);
    }

    /// Construct an empty simulated disk over the world's clock, random
    /// stream, and trace. Latency values must be tick-aligned.
    pub fn init(world: *World, options: DiskOptions) DiskError!Self {
        return initDomain(world, options, null);
    }

    /// Construct the disk of one storage domain. With a domain, every disk
    /// event names it, so evidence from several domains stays unambiguous;
    /// without one, the trace is that of the single shared disk.
    pub fn initDomain(world: *World, options: DiskOptions, domain: ?Domain) DiskError!Self {
        const resolved_options = try resolveOptions(world, options);
        var self: Self = .{
            .world = world,
            .options = resolved_options,
            .domain = domain,
        };
        if (domain) |owned| {
            try self.recordDiskFields("disk.model", &.{
                traceField("contract", .{ .literal = @tagName(model.disk_semantic_contract) }),
                traceField("version", .{ .uint = model.disk_semantic_version }),
                traceField("sector_size", .{ .uint = resolved_options.sector_size }),
                traceField("torn_write", .{ .literal = "sector_prefix" }),
                traceField("reorder", .{ .literal = "crash_global_reverse" }),
                traceField("lifecycle", .{ .literal = "identity_pending" }),
                traceField("hosts", .{ .uint = owned.hosts }),
            });
        } else {
            try self.recordDiskFields("disk.model", &.{
                traceField("contract", .{ .literal = @tagName(model.disk_semantic_contract) }),
                traceField("version", .{ .uint = model.disk_semantic_version }),
                traceField("sector_size", .{ .uint = resolved_options.sector_size }),
                traceField("torn_write", .{ .literal = "sector_prefix" }),
                traceField("reorder", .{ .literal = "crash_global_reverse" }),
                traceField("lifecycle", .{ .literal = "identity_pending" }),
            });
        }
        return self;
    }

    /// Record a disk event, naming this disk's domain when there are several.
    fn recordDiskFields(self: *const Self, name: []const u8, fields: []const world_module.TraceField) DiskError!void {
        const domain = self.domain orelse return try self.world.recordFields(name, fields);
        var buffer: [16]world_module.TraceField = undefined;
        std.debug.assert(fields.len < buffer.len);
        buffer[0] = traceField("domain", .{ .uint = domain.id });
        @memcpy(buffer[1..][0..fields.len], fields);
        try self.world.recordFields(name, buffer[0 .. fields.len + 1]);
    }

    /// This disk's storage domain, or null for the single shared disk.
    pub fn storageDomain(self: *const Self) ?Domain {
        return self.domain;
    }

    /// Return the app-facing disk handle.
    pub fn disk(self: *Self) Disk {
        return .{ .ptr = self, .vtable = &disk_vtable };
    }

    /// The std.Io adapter keeps pathname operations on Disk and addresses
    /// open files by inode. A copy can cross a suspension point safely.
    pub const FileIo = struct {
        disk: Disk,
        inode: u64,

        pub fn retain(io: FileIo) std.mem.Allocator.Error!void {
            const sim = fromDisk(io.disk) orelse return;
            const result = try sim.open_inodes.getOrPut(sim.world.allocator, io.inode);
            if (!result.found_existing) result.value_ptr.* = .{};
            result.value_ptr.count += 1;
        }

        pub fn release(io: FileIo) void {
            const sim = fromDisk(io.disk) orelse return;
            const entry = sim.open_inodes.getPtr(io.inode).?;
            entry.count -= 1;
            if (entry.count != 0) return;
            if (entry.detached) |*file| {
                sim.dropPendingWritesFor(file.id);
                file.deinit(sim.world.allocator);
            }
            _ = sim.open_inodes.remove(io.inode);
        }

        pub fn read(io: FileIo, options: Disk.Read) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.read(options, io.inode);
            return io.disk.read(options);
        }

        pub fn write(io: FileIo, options: Disk.Write) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.write(options, io.inode);
            return io.disk.write(options);
        }

        pub fn sync(io: FileIo, options: Disk.Sync) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.sync(options, io.inode);
            return io.disk.sync(options);
        }

        pub fn setLength(io: FileIo, options: Disk.SetLength) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.setLength(options, io.inode);
            return io.disk.setLength(options);
        }

        pub fn setTimes(io: FileIo, options: Disk.SetTimes) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.setTimes(options, io.inode);
            return io.disk.setTimes(options);
        }

        pub fn setMode(io: FileIo, options: Disk.SetMode) DiskError!void {
            if (fromDisk(io.disk)) |sim| return sim.setMode(options, io.inode);
            return io.disk.setMode(options);
        }
    };

    /// A pathname socket must acquire its kind on the same tick as its
    /// directory entry. No task can run between creation and this lookup.
    pub fn createSocketFile(handle: Disk, path: []const u8) DiskError!Disk.StatResult {
        try handle.write(.{ .path = path, .offset = 0, .bytes = &.{} });
        const sim = fromDisk(handle) orelse return handle.stat(.{ .path = path });
        const file = sim.findFile(path) orelse return error.FileNotFound;
        return .{ .inode = file.inode, .size = sim.visibleLengthOf(file) };
    }

    fn fromDisk(handle: Disk) ?*Self {
        return if (handle.vtable == &disk_vtable) fromOpaque(handle.ptr) else null;
    }

    /// Return the harness-facing fault and crash control handle.
    pub fn control(self: *Self) DiskControl {
        return .{ .ptr = self, .vtable = &control_vtable };
    }

    /// The configured sector size in bytes.
    pub fn sectorSize(self: *const Self) u64 {
        return self.options.sector_size;
    }

    /// Register the single observer notified after each crash lands.
    pub fn setCrashObserver(self: *Self, observer: CrashObserver) void {
        self.crash_observer = observer;
    }

    /// Attach the simulation scheduler used to park task-side disk calls.
    /// Bare callers keep the synchronous `World.runFor` behavior.
    pub fn attachLatencyRuntime(self: *Self, runtime: DiskLatencyRuntime) void {
        self.latency_runtime = runtime;
    }

    /// Free all in-memory files, directories, and pending operations.
    pub fn deinit(self: *Self) void {
        for (self.files.items) |*file| file.deinit(self.world.allocator);
        self.files.deinit(self.world.allocator);
        var opened = self.open_inodes.valueIterator();
        while (opened.next()) |entry| {
            if (entry.detached) |*file| file.deinit(self.world.allocator);
        }
        self.open_inodes.deinit(self.world.allocator);
        for (self.directories.items) |*directory| directory.deinit(self.world.allocator);
        self.directories.deinit(self.world.allocator);
        for (self.pending_writes.items) |*pending| pending.deinit(self.world.allocator);
        self.pending_writes.deinit(self.world.allocator);
        for (self.pending_metadata.items) |*pending| pending.deinit(self.world.allocator);
        self.pending_metadata.deinit(self.world.allocator);
        self.* = undefined;
    }

    fn setFaults(self: *Self, faults: DiskFaultOptions) DiskError!void {
        try faults.read_error_rate.validate();
        try faults.write_error_rate.validate();
        try faults.corrupt_read_rate.validate();
        try faults.crash_lost_write_rate.validate();
        try faults.crash_torn_write_rate.validate();
        try faults.crash_reordered_write_rate.validate();
        try faults.crash_lost_metadata_rate.validate();
        self.faults = faults;
    }

    fn setCrashProfile(self: *Self, profile: model.CrashProfile) DiskError!void {
        const faults = self.faults.withCrashProfile(profile);
        var buffers: [4][32]u8 = undefined;
        try self.recordDiskFields("disk.crash_profile", &.{
            traceField("name", .{ .literal = @tagName(profile) }),
            traceField("lost_write", .{ .literal = formatRate(&buffers[0], faults.crash_lost_write_rate) }),
            traceField("torn_write", .{ .literal = formatRate(&buffers[1], faults.crash_torn_write_rate) }),
            traceField("reordered_write", .{ .literal = formatRate(&buffers[2], faults.crash_reordered_write_rate) }),
            traceField("lost_metadata", .{ .literal = formatRate(&buffers[3], faults.crash_lost_metadata_rate) }),
        });
        self.faults = faults;
    }

    fn formatRate(buffer: *[32]u8, rate: env_module.BuggifyRate) []const u8 {
        return std.fmt.bufPrint(buffer, "{}/{}", .{ rate.numerator, rate.denominator }) catch unreachable;
    }

    fn corruptSector(self: *Self, path: []const u8, offset: u64) DiskError!void {
        try self.validatePath(path);
        try self.validateRange(offset, @intCast(self.options.sector_size));

        const file = self.findFile(path) orelse return error.FileNotFound;
        const sector = try self.getOrCreateSector(file, offset / self.options.sector_size);
        sector.corrupt = true;
        sector.corrupt_at_op = self.next_op_id;

        try self.recordDiskFields("disk.fault", &.{
            traceField("path", .{ .text = path }),
            traceField("offset", .{ .uint = offset }),
            traceField("kind", .{ .literal = "scripted_corruption" }),
        });
    }

    fn read(self: *Self, options: Read, inode: ?u64) DiskError!void {
        try self.validatePath(options.path);
        try self.validateRange(options.offset, options.buffer.len);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();

        // A page fill for the adapter's own read-modify-write is not an
        // application read: a transient fault rolled here would be written
        // back and become durable.
        if (!options.internal and try self.rollFault(op_id, options.path, "read_error", self.faults.read_error_rate)) {
            try self.recordRangeOp(
                "disk.read",
                op_id,
                options.path,
                options.offset,
                options.buffer.len,
                "io_error",
                latency_ns,
            );
            return error.ReadError;
        }

        @memset(options.buffer, 0);

        var damaged = false;
        if (try self.resolveFile(options.path, inode)) |file| {
            try self.readSectors(file, options.offset, options.buffer);
            self.overlayPendingWrites(file.id, options.offset, options.buffer);
            damaged = self.damageCorruptSectors(file, options.offset, options.buffer);
        }

        const corrupt = damaged or (!options.internal and
            try self.rollFault(op_id, options.path, "corrupt_read", self.faults.corrupt_read_rate));
        const status = if (corrupt) "corrupt" else "ok";
        // A transient corrupt read damages everything it returned, so a
        // caller that keeps any part of the buffer observes it.
        if (corrupt and !damaged) {
            for (options.buffer) |*byte| byte.* ^= 0xff;
        }

        try self.recordRangeOp(
            "disk.read",
            op_id,
            options.path,
            options.offset,
            options.buffer.len,
            status,
            latency_ns,
        );
    }

    fn write(self: *Self, options: Write, inode: ?u64) DiskError!void {
        try self.validatePath(options.path);
        try self.validateRange(options.offset, options.bytes.len);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (inode == null and self.findDirectory(options.path) != null) {
            try self.recordRangeOp(
                "disk.write",
                op_id,
                options.path,
                options.offset,
                options.bytes.len,
                "is_dir",
                latency_ns,
            );
            return error.IsDir;
        }
        // Before the error roll, so a full disk consumes no decision.
        const written_end = options.logical_len orelse (endOffset(options.offset, options.bytes.len) catch std.math.maxInt(u64));
        const file = try self.resolveFile(options.path, inode);
        if (!self.hasSpaceFor(file, @max(written_end, options.reserve_len orelse 0))) {
            try self.recordRangeOp(
                "disk.write",
                op_id,
                options.path,
                options.offset,
                options.bytes.len,
                "no_space",
                latency_ns,
            );
            return error.NoSpaceLeft;
        }
        if (try self.rollFault(op_id, options.path, "write_error", self.faults.write_error_rate)) {
            try self.recordRangeOp(
                "disk.write",
                op_id,
                options.path,
                options.offset,
                options.bytes.len,
                "io_error",
                latency_ns,
            );
            return error.WriteError;
        }

        try self.appendWrite(op_id, options, file);

        try self.recordRangeOp(
            "disk.write",
            op_id,
            options.path,
            options.offset,
            options.bytes.len,
            "ok",
            latency_ns,
        );
    }

    fn sync(self: *Self, options: Sync, inode: ?u64) DiskError!void {
        try self.validatePath(options.path);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const committed = if (try self.resolveFile(options.path, inode)) |file|
            try self.commitPendingWrites(file)
        else
            0;

        try self.recordDiskFields("disk.sync", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("status", .{ .literal = "ok" }),
            traceField("committed_writes", .{ .uint = committed }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn syncDir(self: *Self, options: SyncDir) DiskError!void {
        try validateLogicalPath(options.path, .directory);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const committed = self.commitPendingMetadata(options.path);

        try self.recordDiskFields("disk.sync_dir", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("status", .{ .literal = "ok" }),
            traceField("committed_metadata", .{ .uint = committed }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn stat(self: *Self, options: Disk.Stat) DiskError!Disk.StatResult {
        try self.validatePath(options.path);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const size = self.visibleLength(options.path) orelse {
            try self.recordPathOp("disk.stat", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        };
        const inode = self.findFile(options.path).?.inode;

        try self.recordDiskFields("disk.stat", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("status", .{ .literal = "ok" }),
            traceField("size", .{ .uint = size }),
            traceField("latency_ns", .{ .uint = latency_ns }),
            traceField("inode", .{ .uint = inode }),
        });
        return .{ .inode = inode, .size = size };
    }

    fn createDir(self: *Self, options: Disk.CreateDir) DiskError!void {
        try validateLogicalPath(options.path, .directory);
        if (std.mem.eql(u8, options.path, ".")) return error.PathAlreadyExists;
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (self.findDirectory(options.path) != null or self.visibleLength(options.path) != null) {
            try self.recordPathOp("disk.create_dir", op_id, options.path, "exists", latency_ns);
            return error.PathAlreadyExists;
        }
        const parent = std.fs.path.dirname(options.path) orelse ".";
        if (!std.mem.eql(u8, parent, ".") and self.findDirectory(parent) == null) {
            try self.recordPathOp("disk.create_dir", op_id, options.path, "parent_not_found", latency_ns);
            return error.FileNotFound;
        }

        const owned_path = try self.world.allocator.dupe(u8, options.path);
        errdefer self.world.allocator.free(owned_path);
        const owned_parent = try self.world.allocator.dupe(u8, parent);
        errdefer self.world.allocator.free(owned_parent);
        try self.directories.ensureUnusedCapacity(self.world.allocator, 1);
        try self.pending_metadata.ensureUnusedCapacity(self.world.allocator, 1);

        const id = self.next_dir_id;
        self.next_dir_id += 1;
        self.directories.appendAssumeCapacity(.{
            .id = id,
            .path = owned_path,
            .mtime_ns = self.timestamp(),
            .metadata_durable = false,
        });
        self.pending_metadata.appendAssumeCapacity(.{
            .op_id = op_id,
            .dir = owned_parent,
            .kind = .{ .create_dir = id },
        });
        try self.recordPathOp("disk.create_dir", op_id, options.path, "ok", latency_ns);
    }

    fn setTimes(self: *Self, options: Disk.SetTimes, inode: ?u64) DiskError!void {
        try validateLogicalPath(options.path, .directory);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (std.mem.eql(u8, options.path, ".")) {
            if (options.access_ns) |time| self.root_atime_ns = time;
            if (options.modify_ns) |time| self.root_mtime_ns = time;
        } else if (if (inode == null) self.findDirectory(options.path) else null) |directory| {
            if (options.access_ns) |time| directory.atime_ns = time;
            if (options.modify_ns) |time| directory.mtime_ns = time;
        } else if (try self.resolveFile(options.path, inode)) |file| {
            // Times are observable attributes of the identity, retained
            // across a crash; they are not pending data.
            if (options.access_ns) |time| file.atime_ns = time;
            if (options.modify_ns) |time| file.mtime_ns = time;
        } else {
            try self.recordPathOp("disk.set_times", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        }

        try self.recordDiskFields("disk.set_times", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("access_ns", if (options.access_ns) |time| .{ .uint = time } else .{ .literal = "unchanged" }),
            traceField("modify_ns", if (options.modify_ns) |time| .{ .uint = time } else .{ .literal = "unchanged" }),
            traceField("status", .{ .literal = "ok" }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn setMode(self: *Self, options: Disk.SetMode, inode: ?u64) DiskError!void {
        try validateLogicalPath(options.path, .directory);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (std.mem.eql(u8, options.path, ".")) {
            self.root_mode = options.mode;
        } else if (if (inode == null) self.findDirectory(options.path) else null) |directory| {
            directory.mode = options.mode;
        } else if (try self.resolveFile(options.path, inode)) |file| {
            file.mode = options.mode;
        } else {
            try self.recordPathOp("disk.set_mode", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        }
        try self.recordDiskFields("disk.set_mode", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("mode", .{ .uint = options.mode }),
            traceField("status", .{ .literal = "ok" }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn deleteDir(self: *Self, options: Disk.DeleteDir) DiskError!void {
        try validateLogicalPath(options.path, .directory);
        if (std.mem.eql(u8, options.path, ".")) return error.InvalidPath;
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const index = for (self.directories.items, 0..) |directory, index| {
            if (std.mem.eql(u8, directory.path, options.path)) break index;
        } else {
            if (self.findFile(options.path) != null) {
                try self.recordPathOp("disk.delete_dir", op_id, options.path, "not_dir", latency_ns);
                return error.NotDir;
            }
            try self.recordPathOp("disk.delete_dir", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        };
        if (self.directoryHasChild(options.path)) {
            try self.recordPathOp("disk.delete_dir", op_id, options.path, "not_empty", latency_ns);
            return error.DirNotEmpty;
        }

        const parent = try self.ownedParentDir(options.path);
        var parent_owned = true;
        errdefer if (parent_owned) self.world.allocator.free(parent);
        try self.pending_metadata.ensureUnusedCapacity(self.world.allocator, 1);
        const removed = self.directories.orderedRemove(index);
        self.pending_metadata.appendAssumeCapacity(.{
            .op_id = op_id,
            .dir = parent,
            .kind = .{ .delete_dir = removed },
        });
        parent_owned = false;
        try self.recordPathOp("disk.delete_dir", op_id, options.path, "ok", latency_ns);
    }

    /// Any visible entry below `path`, durable or not.
    fn directoryHasChild(self: *Self, path: []const u8) bool {
        for (self.directories.items) |directory| {
            if (isDescendant(path, directory.path)) return true;
        }
        for (self.files.items) |file| {
            if (isDescendant(path, file.path)) return true;
        }
        return false;
    }

    fn statDir(self: *Self, options: Disk.StatDir) DiskError!Disk.StatDirResult {
        try validateLogicalPath(options.path, .directory);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (std.mem.eql(u8, options.path, ".")) {
            try self.recordPathOp("disk.stat_dir", op_id, options.path, "ok", latency_ns);
            return .{ .inode = 1, .mtime_ns = self.root_mtime_ns, .atime_ns = self.root_atime_ns, .mode = self.root_mode };
        }
        const directory = self.findDirectory(options.path) orelse {
            try self.recordPathOp("disk.stat_dir", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        };
        try self.recordPathOp("disk.stat_dir", op_id, options.path, "ok", latency_ns);
        return .{
            .inode = directoryInode(directory.id),
            .mtime_ns = directory.mtime_ns,
            .atime_ns = directory.atime_ns,
            .mode = directory.mode,
        };
    }

    fn readDir(self: *Self, options: Disk.ReadDir) DiskError!Disk.DirList {
        try validateLogicalPath(options.path, .directory);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (!std.mem.eql(u8, options.path, ".") and self.findDirectory(options.path) == null) {
            try self.recordPathOp("disk.read_dir", op_id, options.path, "not_found", latency_ns);
            return error.FileNotFound;
        }

        var entries: std.ArrayList(Disk.DirEntry) = .empty;
        errdefer {
            for (entries.items) |entry| options.allocator.free(entry.name);
            entries.deinit(options.allocator);
        }
        for (self.directories.items) |directory| {
            const name = directChildName(options.path, directory.path) orelse continue;
            try model.appendDirEntry(&entries, options.allocator, name, .directory, directoryInode(directory.id));
        }
        for (self.files.items) |file| {
            const name = directChildName(options.path, file.path) orelse continue;
            try model.appendDirEntry(&entries, options.allocator, name, .file, file.inode);
        }
        try self.recordPathOp("disk.read_dir", op_id, options.path, "ok", latency_ns);
        return .{
            .allocator = options.allocator,
            .entries = try entries.toOwnedSlice(options.allocator),
        };
    }

    fn readSome(self: *Self, options: Disk.ReadSome) DiskError!usize {
        try self.validatePath(options.path);
        try validateByteRange(options.offset, options.buffer.len);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const size = self.visibleLength(options.path) orelse {
            try self.recordRangeOp(
                "disk.read_some",
                op_id,
                options.path,
                options.offset,
                options.buffer.len,
                "not_found",
                latency_ns,
            );
            return error.FileNotFound;
        };

        if (try self.rollFault(op_id, options.path, "read_error", self.faults.read_error_rate)) {
            try self.recordRangeOp(
                "disk.read_some",
                op_id,
                options.path,
                options.offset,
                options.buffer.len,
                "io_error",
                latency_ns,
            );
            return error.ReadError;
        }

        const read_len: usize = if (options.offset >= size)
            0
        else
            @intCast(@min(@as(u64, @intCast(options.buffer.len)), size - options.offset));

        var damaged = false;
        if (read_len > 0) {
            @memset(options.buffer[0..read_len], 0);
            const file = self.findFile(options.path).?;
            try self.readBytes(file, options.offset, options.buffer[0..read_len]);
            self.overlayPendingWrites(file.id, options.offset, options.buffer[0..read_len]);
            damaged = self.damageCorruptSectors(file, options.offset, options.buffer[0..read_len]);
        }

        const corrupt = read_len > 0 and
            (damaged or try self.rollFault(op_id, options.path, "corrupt_read", self.faults.corrupt_read_rate));
        const status = if (corrupt) "corrupt" else "ok";
        if (corrupt and !damaged) {
            for (options.buffer[0..read_len]) |*byte| byte.* ^= 0xff;
        }

        try self.recordDiskFields("disk.read_some", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = options.path }),
            traceField("offset", .{ .uint = options.offset }),
            traceField("requested_len", .{ .uint = @intCast(options.buffer.len) }),
            traceField("read_len", .{ .uint = @intCast(read_len) }),
            traceField("status", .{ .literal = status }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
        return read_len;
    }

    /// A length change is pending data on the file's identity, like a
    /// write: it becomes durable with a file sync, and a crash can lose it.
    fn setLength(self: *Self, options: Disk.SetLength, inode: ?u64) DiskError!void {
        try self.validatePath(options.path);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const file = try self.resolveFile(options.path, inode) orelse {
            try self.recordMetadataOp("disk.set_length", op_id, options.path, options.len, "not_found", latency_ns);
            return error.FileNotFound;
        };
        // Extension allocates like a write does, so it obeys the same limit.
        if (!self.hasSpaceFor(file, options.len)) {
            try self.recordMetadataOp("disk.set_length", op_id, options.path, options.len, "no_space", latency_ns);
            return error.NoSpaceLeft;
        }

        const path = try self.world.allocator.dupe(u8, options.path);
        var path_owned = true;
        defer if (path_owned) self.world.allocator.free(path);
        try self.pending_writes.ensureUnusedCapacity(self.world.allocator, 1);
        try self.recordMetadataOp("disk.set_length", op_id, options.path, options.len, "ok", latency_ns);

        if (self.visibleLengthOf(file) != options.len) file.mtime_ns = self.timestamp();
        self.pending_writes.appendAssumeCapacity(.{
            .op_id = op_id,
            .file_id = file.id,
            .path = path,
            .op = .{ .set_length = options.len },
        });
        path_owned = false;
    }

    /// Unlinking removes the name only. The identity's pending data stays
    /// attached to it, so a crash that loses the delete restores the file
    /// with whatever of that data survives.
    fn delete(self: *Self, options: Disk.Delete) DiskError!void {
        try self.validatePath(options.path);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        const index = self.findFileIndex(options.path) orelse {
            try self.recordLifecycleOp("disk.delete", op_id, options.path, null, "not_found", latency_ns);
            return error.FileNotFound;
        };

        const dir = try self.ownedParentDir(options.path);
        var dir_owned = true;
        errdefer if (dir_owned) self.world.allocator.free(dir);
        try self.pending_metadata.ensureUnusedCapacity(self.world.allocator, 1);
        try self.recordLifecycleOp("disk.delete", op_id, options.path, null, "ok", latency_ns);

        const deleted = self.files.orderedRemove(index);
        self.pending_metadata.appendAssumeCapacity(.{
            .op_id = op_id,
            .dir = dir,
            .kind = .{ .delete = deleted },
        });
        dir_owned = false;
    }

    /// Rename moves a name between identities' namespace slots and commits
    /// no data: unsynced data stays pending on the renamed identity, and a
    /// replaced identity keeps its own pending data in case the rename is
    /// lost.
    fn rename(self: *Self, options: Disk.Rename) DiskError!void {
        try self.validatePath(options.old_path);
        try self.validatePath(options.new_path);
        try self.beginOp();

        const op_id = self.consumeOpId();
        const latency_ns = try self.advanceLatency();
        if (self.findDirectory(options.new_path) != null) {
            try self.recordLifecycleOp("disk.rename", op_id, options.old_path, options.new_path, "is_dir", latency_ns);
            return error.IsDir;
        }
        const old_index = self.findFileIndex(options.old_path) orelse {
            try self.recordLifecycleOp("disk.rename", op_id, options.old_path, options.new_path, "not_found", latency_ns);
            return error.FileNotFound;
        };
        if (std.mem.eql(u8, options.old_path, options.new_path)) {
            try self.recordLifecycleOp("disk.rename", op_id, options.old_path, options.new_path, "ok", latency_ns);
            return;
        }

        const owned_old_path = try self.world.allocator.dupe(u8, options.old_path);
        var old_path_owned = true;
        errdefer if (old_path_owned) self.world.allocator.free(owned_old_path);
        const owned_new_path = try self.world.allocator.dupe(u8, options.new_path);
        var new_path_owned = true;
        errdefer if (new_path_owned) self.world.allocator.free(owned_new_path);
        const old_dir = try self.ownedParentDir(options.old_path);
        var old_dir_owned = true;
        errdefer if (old_dir_owned) self.world.allocator.free(old_dir);
        const new_dir = try self.ownedParentDir(options.new_path);
        var new_dir_owned = true;
        errdefer if (new_dir_owned) self.world.allocator.free(new_dir);
        try self.pending_metadata.ensureUnusedCapacity(self.world.allocator, 1);
        try self.recordLifecycleOp("disk.rename", op_id, options.old_path, options.new_path, "ok", latency_ns);

        var file_index = old_index;
        var replaced: ?File = null;
        if (self.findFileIndex(options.new_path)) |new_index| {
            replaced = self.files.orderedRemove(new_index);
            if (new_index < file_index) file_index -= 1;
        }
        const file = &self.files.items[file_index];
        self.world.allocator.free(file.path);
        file.path = owned_new_path;
        new_path_owned = false;

        self.pending_metadata.appendAssumeCapacity(.{
            .op_id = op_id,
            .dir = old_dir,
            .other_dir = if (std.mem.eql(u8, old_dir, new_dir)) null else new_dir,
            .kind = .{ .rename = .{
                .file_id = file.id,
                .old_path = owned_old_path,
                .replaced = replaced,
            } },
        });
        old_path_owned = false;
        old_dir_owned = false;
        if (std.mem.eql(u8, old_dir, new_dir)) {
            self.world.allocator.free(new_dir);
        }
        new_dir_owned = false;
    }

    fn crash(self: *Self, _: Crash) DiskError!void {
        try self.crashWithTrigger(null);
    }

    fn crashWithTrigger(self: *Self, trigger: ?*DiskControl.CrashTrigger) DiskError!void {
        // A control action, not a data operation: it must neither consume
        // armed-crash budget nor recursively trigger itself.
        try self.ensureRunning();

        // Crash is one externally visible transaction. Build the recovered
        // durable state off to the side while recording every seeded choice
        // and classification under one world checkpoint. Only after the
        // final summary and observer trace succeed do we swap the staged
        // state in and notify process-local owners.
        const checkpoint = world_module.internal.transactionCheckpoint(self.world);
        errdefer world_module.internal.rollbackTransaction(self.world, checkpoint);
        var staged = try CrashStage.init(self);
        defer staged.deinit();

        // Namespace first: which identities survive, under which names.
        // Data is then resolved only for surviving identities, so a lost
        // create or a kept delete takes its unsynced data with it.
        const pending_metadata_count = staged.pending_metadata.items.len;
        var metadata_kept: u64 = 0;
        var metadata_lost: u64 = 0;
        var metadata_index = staged.pending_metadata.items.len;
        while (metadata_index > 0) {
            metadata_index -= 1;
            const pending = &staged.pending_metadata.items[metadata_index];
            if (try self.rollFault(
                pending.op_id,
                pending.dir,
                "crash_lost_metadata",
                self.faults.crash_lost_metadata_rate,
            )) {
                try staged.rollbackPendingMetadata(pending);
                metadata_lost += 1;
                try self.recordCrashMetadata(pending, "lost");
            } else {
                try staged.markMetadataDurable(pending);
                metadata_kept += 1;
                try self.recordCrashMetadata(pending, "kept");
            }
        }

        const pending_count = self.pending_writes.items.len;
        var landed: u64 = 0;
        var lost: u64 = 0;
        var torn: u64 = 0;
        var reordered: u64 = 0;
        var orphaned: u64 = 0;
        const CrashLanding = struct { index: usize, torn_len: ?usize = null };
        var landing = std.ArrayList(CrashLanding).empty;
        defer landing.deinit(self.world.allocator);
        var reorder_requested = false;

        for (self.pending_writes.items, 0..) |*pending, index| {
            if (staged.findFileById(pending.file_id) == null) {
                // No eligible state: the identity did not survive, so no
                // fault decision is spent on its data.
                orphaned += 1;
                try self.recordCrashWrite(pending, "orphaned", null);
                continue;
            }

            if (try self.rollFault(
                pending.op_id,
                pending.path,
                "crash_lost_write",
                self.faults.crash_lost_write_rate,
            )) {
                lost += 1;
                try self.recordCrashWrite(pending, "lost", null);
                continue;
            }

            if (pending.op == .write) {
                if (try self.rollFault(
                    pending.op_id,
                    pending.path,
                    "crash_torn_write",
                    self.faults.crash_torn_write_rate,
                )) {
                    // Select the outcome now, but apply it in the same
                    // sequence as full writes and length changes.
                    try landing.append(self.world.allocator, .{
                        .index = index,
                        .torn_len = try self.chooseTornLength(pending.op.write.bytes.len),
                    });
                    continue;
                }
            }

            if (try self.rollFault(
                pending.op_id,
                pending.path,
                "crash_reordered_write",
                self.faults.crash_reordered_write_rate,
            )) {
                reorder_requested = true;
            }

            try landing.append(self.world.allocator, .{ .index = index });
        }

        const apply_reordered = reorder_requested and landing.items.len > 1;
        for (0..landing.items.len) |order| {
            const index = if (apply_reordered) landing.items.len - 1 - order else order;
            const item = landing.items[index];
            const pending = &self.pending_writes.items[item.index];
            if (item.torn_len) |torn_len| {
                try staged.applyTornWrite(pending, torn_len);
                torn += 1;
                try self.recordCrashWrite(pending, "torn", torn_len);
            } else {
                try staged.applyFullWrite(pending);
                if (apply_reordered) {
                    reordered += 1;
                    try self.recordCrashWrite(pending, "reordered", null);
                } else {
                    landed += 1;
                    try self.recordCrashWrite(pending, "landed", null);
                }
            }
        }
        staged.clearPendingMetadata();
        try staged.validateChangedPaths();
        try staged.prepareCommit();

        const crash_fields = [_]world_module.TraceField{
            traceField("pending_writes", .{ .uint = @intCast(pending_count) }),
            traceField("landed", .{ .uint = landed }),
            traceField("lost", .{ .uint = lost }),
            traceField("torn", .{ .uint = torn }),
            traceField("reordered", .{ .uint = reordered }),
            traceField("orphaned", .{ .uint = orphaned }),
            traceField("pending_metadata", .{ .uint = @intCast(pending_metadata_count) }),
            traceField("metadata_kept", .{ .uint = metadata_kept }),
            traceField("metadata_lost", .{ .uint = metadata_lost }),
        };
        if (trigger) |tracked| {
            try self.recordDiskFields("disk.crash", &(crash_fields ++ .{
                traceField("armed_event", .{ .uint = tracked.armed_event.? }),
            }));
        } else {
            try self.recordDiskFields("disk.crash", &crash_fields);
        }
        const crash_event = self.world.event_index - 1;

        if (self.crash_observer) |observer| try observer.prepare(observer.ptr);

        staged.commit();
        self.clearPendingWrites();
        self.clearPendingMetadata();
        // Publish the firing outcome only after every fallible part of the
        // landing succeeded, and before the observer can retire task stacks.
        if (trigger) |tracked| tracked.fired = true;
        // Later DiskCrashed errors are effects of this crash.
        self.world.last_fault = .{ .event = crash_event, .decision = null };
        self.armed_crash_budget = null;
        self.armed_crash_trigger = null;
        self.crashed = true;

        if (self.crash_observer) |observer| observer.commit(observer.ptr);
    }

    fn restart(self: *Self, _: Restart) DiskError!void {
        self.crashed = false;
        try self.recordDiskFields("disk.restart", &.{
            traceField("status", .{ .literal = "ok" }),
        });
    }

    fn resolveOptions(world: *World, options: DiskOptions) DiskError!ResolvedOptions {
        if (options.sector_size == 0) return error.InvalidAlignment;
        if (options.sector_size > std.math.maxInt(usize)) return error.InvalidRange;
        const min_latency_ns = options.min_latency_ns orelse world.clock().tick_ns;
        const tick_ns = world.clock().tick_ns;
        if (min_latency_ns % tick_ns != 0) return error.DurationNotTickAligned;
        if (options.latency_jitter_ns % tick_ns != 0) return error.DurationNotTickAligned;
        return .{
            .sector_size = options.sector_size,
            .min_latency_ns = min_latency_ns,
            .latency_jitter_ns = options.latency_jitter_ns,
        };
    }

    fn validatePath(_: *const Self, path: []const u8) DiskError!void {
        try validateLogicalPath(path, .file);
    }

    fn ensureRunning(self: *const Self) DiskError!void {
        if (self.crashed) return error.DiskCrashed;
    }

    /// Entry gate for every data and metadata operation. An armed
    /// operation-count crash fires here, at the boundary between
    /// operations: the operation that finds the budget exhausted crashes
    /// the disk before doing any work and fails like any post-crash
    /// operation.
    fn beginOp(self: *Self) DiskError!void {
        try self.ensureRunning();
        if (self.armed_crash_budget) |budget| {
            if (budget == 0) {
                // Distinguishes an armed crash from one the harness requested.
                try self.recordDiskFields("disk.fault", &.{
                    traceField("kind", .{ .literal = "armed_crash" }),
                    traceField("fired", .{ .literal = "true" }),
                });
                try self.crashWithTrigger(self.armed_crash_trigger);
                return error.DiskCrashed;
            }
            self.armed_crash_budget = budget - 1;
        }
    }

    /// Where a torn write tears: a seeded whole number of sectors, at least
    /// one and fewer than all of them. A write of one sector cannot tear and
    /// lands nothing; a write of two has a single tear point and draws
    /// nothing. A zero draw, as reduction substitutes, lands one sector.
    fn chooseTornLength(self: *Self, write_len: usize) DiskError!usize {
        const sector_size: usize = @intCast(self.options.sector_size);
        const sectors = write_len / sector_size;
        if (sectors < 2) return 0;
        if (sectors == 2) return sector_size;
        const extra = try self.world.chooseIntLessThan("disk.fault.crash_torn_sectors", u64, sectors - 1);
        return (@as(usize, @intCast(extra)) + 1) * sector_size;
    }

    fn crashAfterOps(self: *Self, ops: u64) DiskError!void {
        try self.armCrash(ops, null);
    }

    fn armCrash(self: *Self, ops: u64, trigger: ?*DiskControl.CrashTrigger) DiskError!void {
        try self.ensureRunning();
        try self.recordDiskFields("disk.fault", &.{
            traceField("kind", .{ .literal = "armed_crash" }),
            traceField("after_ops", .{ .uint = ops }),
        });
        self.armed_crash_budget = ops;
        self.armed_crash_trigger = trigger;
        if (trigger) |tracked| {
            tracked.fired = false;
            tracked.armed_event = self.world.event_index - 1;
        }
    }

    fn disarmCrash(self: *Self) DiskError!bool {
        if (self.armed_crash_budget == null) return false;
        try self.recordDiskFields("disk.fault", &.{
            traceField("kind", .{ .literal = "armed_crash" }),
            traceField("disarmed", .{ .literal = "true" }),
        });
        self.armed_crash_budget = null;
        self.armed_crash_trigger = null;
        return true;
    }

    fn validateRange(self: *const Self, offset: u64, len: usize) DiskError!void {
        const len_u64: u64 = @intCast(len);
        if (offset % self.options.sector_size != 0) return error.InvalidAlignment;
        if (len_u64 % self.options.sector_size != 0) return error.InvalidAlignment;
        if (std.math.maxInt(u64) - offset < len_u64) return error.InvalidRange;
    }

    fn ownedParentDir(self: *Self, path: []const u8) DiskError![]u8 {
        const parent = std.fs.path.dirname(path) orelse ".";
        return try self.world.allocator.dupe(u8, parent);
    }

    fn consumeOpId(self: *Self) u64 {
        const op_id = self.next_op_id;
        self.next_op_id += 1;
        return op_id;
    }

    fn advanceLatency(self: *Self) DiskError!clock_module.Duration {
        const latency_ns = try self.latency();
        if (latency_ns == 0) return latency_ns;
        if (std.math.maxInt(clock_module.Timestamp) - self.world.now() < latency_ns) {
            return error.ClockOverflow;
        }
        const deadline_ns = self.world.now() + latency_ns;
        if (self.latency_runtime) |runtime| {
            if (runtime.inTask()) {
                try runtime.waitUntil(deadline_ns);
                std.debug.assert(self.world.now() >= deadline_ns);
                return latency_ns;
            }
        }
        try self.world.runFor(latency_ns);
        return latency_ns;
    }

    fn latency(self: *Self) DiskError!clock_module.Duration {
        const jitter_ns = self.options.latency_jitter_ns;
        if (jitter_ns == 0) return self.options.min_latency_ns;

        // Options near the clock's range would overflow here, before
        // `advanceLatency` can report the deadline past the clock's end.
        const tick_ns = self.world.clock().tick_ns;
        const choices = std.math.add(clock_module.Duration, jitter_ns / tick_ns, 1) catch return error.ClockOverflow;
        const jitter_ticks = try self.world.chooseIntLessThan(
            "disk.latency",
            clock_module.Duration,
            choices,
        );
        // `jitter_ticks * tick_ns` is at most `jitter_ns`.
        return std.math.add(clock_module.Duration, self.options.min_latency_ns, jitter_ticks * tick_ns) catch error.ClockOverflow;
    }

    fn rollFault(
        self: *Self,
        op_id: u64,
        path: []const u8,
        comptime kind: []const u8,
        rate: env_module.BuggifyRate,
    ) DiskError!bool {
        try rate.validate();
        if (rate.numerator == 0) return false;

        const roll = try self.world.chooseIntLessThan(
            "disk.fault." ++ kind,
            u32,
            rate.denominator,
        );
        const fired = rate.fires(roll);

        var rate_buffer: [32]u8 = undefined;
        const rate_literal = std.fmt.bufPrint(
            &rate_buffer,
            "{}/{}",
            .{ rate.numerator, rate.denominator },
        ) catch unreachable;

        try self.recordDiskFields("disk.fault", &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = path }),
            traceField("kind", .{ .literal = kind }),
            traceField("rate", .{ .literal = rate_literal }),
            traceField("roll", .{ .uint = roll }),
            traceField("fired", .{ .literal = if (fired) "true" else "false" }),
        });
        if (fired) self.world.noteFault(true);

        return fired;
    }

    /// Resolve after disk latency, when the file may have changed names
    /// or moved into or out of the namespace undo log. A missing inode
    /// must never fall back to a replacement at the same path.
    fn resolveFile(self: *Self, path: []const u8, inode: ?u64) DiskError!?*File {
        const id = inode orelse return self.findFile(path);
        return self.findLinked(id) orelse self.findUnlinked(id) orelse error.FileNotFound;
    }

    fn findLinked(self: *Self, inode: u64) ?*File {
        for (self.files.items) |*file| {
            if (file.inode == inode) return file;
        }
        return null;
    }

    fn findUnlinked(self: *Self, inode: u64) ?*File {
        const open = self.open_inodes.getPtr(inode) orelse return null;
        if (open.detached) |*file| return file;
        for (self.pending_metadata.items) |*pending| {
            const removed = pending.removedFile() orelse continue;
            if (removed.*) |*file| {
                if (file.inode == inode) return file;
            }
        }
        return null;
    }

    fn findFile(self: *Self, path: []const u8) ?*File {
        for (self.files.items) |*file| {
            if (std.mem.eql(u8, file.path, path)) return file;
        }
        return null;
    }

    fn findDirectory(self: *Self, path: []const u8) ?*Directory {
        for (self.directories.items) |*directory| {
            if (std.mem.eql(u8, directory.path, path)) return directory;
        }
        return null;
    }

    fn findDirectoryIndexById(self: *Self, id: DirId) ?usize {
        for (self.directories.items, 0..) |directory, index| {
            if (directory.id == id) return index;
        }
        return null;
    }

    fn findFileIndex(self: *Self, path: []const u8) ?usize {
        for (self.files.items, 0..) |*file, index| {
            if (std.mem.eql(u8, file.path, path)) return index;
        }
        return null;
    }

    fn findFileById(self: *Self, id: FileId) ?*File {
        for (self.files.items) |*file| {
            if (file.id == id) return file;
        }
        return null;
    }

    fn findFileIndexById(self: *Self, id: FileId) ?usize {
        for (self.files.items, 0..) |*file, index| {
            if (file.id == id) return index;
        }
        return null;
    }

    fn allocateFileInode(self: *Self) u64 {
        const inode = self.next_file_inode;
        self.next_file_inode += 1;
        return inode;
    }

    /// Create a visible, not-yet-durable identity at `path` together with
    /// its pending namespace record. Parent-directory sync makes the name
    /// durable independently of any data written to it.
    fn createFileIdentity(self: *Self, op_id: u64, path: []const u8) DiskError!*File {
        const owned_path = try self.world.allocator.dupe(u8, path);
        errdefer self.world.allocator.free(owned_path);
        const dir = try self.ownedParentDir(path);
        errdefer self.world.allocator.free(dir);
        try self.files.ensureUnusedCapacity(self.world.allocator, 1);
        try self.pending_metadata.ensureUnusedCapacity(self.world.allocator, 1);

        const id = self.next_file_id;
        self.next_file_id += 1;
        self.files.appendAssumeCapacity(.{
            .id = id,
            .inode = self.allocateFileInode(),
            .path = owned_path,
            .mtime_ns = self.timestamp(),
            .metadata_durable = false,
        });
        self.pending_metadata.appendAssumeCapacity(.{
            .op_id = op_id,
            .dir = dir,
            .kind = .{ .create = id },
        });
        return &self.files.items[self.files.items.len - 1];
    }

    /// Record a write against the identity at `path`, creating the identity
    /// first when the path has none. An empty write only creates. Every
    /// allocation precedes the first state change.
    fn appendWrite(self: *Self, op_id: u64, options: Write, existing: ?*File) DiskError!void {
        var pending: ?PendingWrite = null;
        errdefer if (pending) |*owned| owned.deinit(self.world.allocator);
        if (options.bytes.len != 0 or options.logical_len != null) {
            try self.pending_writes.ensureUnusedCapacity(self.world.allocator, 1);
            const path = try self.world.allocator.dupe(u8, options.path);
            errdefer self.world.allocator.free(path);
            const bytes = try self.world.allocator.dupe(u8, options.bytes);
            pending = .{
                .op_id = op_id,
                .file_id = undefined,
                .path = path,
                .op = .{ .write = .{
                    .offset = options.offset,
                    .bytes = bytes,
                    .logical_len = options.logical_len,
                } },
            };
        }

        const file = existing orelse try self.createFileIdentity(op_id, options.path);
        if (options.bytes.len != 0) file.mtime_ns = self.timestamp();
        if (pending) |*owned| {
            owned.file_id = file.id;
            self.pending_writes.appendAssumeCapacity(owned.*);
            pending = null;
        }
    }

    /// Discard the pending data of an identity that can no longer return,
    /// because its removal became durable.
    fn dropPendingWritesFor(self: *Self, file_id: FileId) void {
        var index: usize = 0;
        while (index < self.pending_writes.items.len) {
            if (self.pending_writes.items[index].file_id != file_id) {
                index += 1;
                continue;
            }
            var pending = self.pending_writes.orderedRemove(index);
            pending.deinit(self.world.allocator);
        }
    }

    /// File sync: make the identity's pending data durable, in order.
    fn commitPendingWrites(self: *Self, file: *File) DiskError!u64 {
        const file_id = file.id;
        var committed: u64 = 0;
        var index: usize = 0;
        while (index < self.pending_writes.items.len) {
            if (self.pending_writes.items[index].file_id != file_id) {
                index += 1;
                continue;
            }

            try self.applyPendingToFile(file, &self.pending_writes.items[index]);
            var pending = self.pending_writes.orderedRemove(index);
            pending.deinit(self.world.allocator);
            committed += 1;
        }

        return committed;
    }

    fn clearPendingWrites(self: *Self) void {
        for (self.pending_writes.items) |*pending| pending.deinit(self.world.allocator);
        self.pending_writes.clearRetainingCapacity();
    }

    fn commitPendingMetadata(self: *Self, dir: []const u8) u64 {
        var committed: u64 = 0;
        var index: usize = 0;
        while (index < self.pending_metadata.items.len) {
            const pending = &self.pending_metadata.items[index];
            if (!markPendingMetadataDirSynced(pending, dir)) {
                index += 1;
                continue;
            }

            if (!pendingMetadataSynced(pending)) {
                index += 1;
                continue;
            }

            var removed = self.pending_metadata.orderedRemove(index);
            defer removed.deinit(self.world.allocator);
            committed += self.commitMetadataRecord(&removed, &index);
            if (removed.kind == .delete_dir) {
                if (removed.kind.delete_dir) |*directory| {
                    committed += self.commitMetadataUnder(directory.path, removed.op_id);
                    // The cascade may have removed earlier records.
                    index = 0;
                }
            }
        }
        return committed;
    }

    /// A durable destination depends on the earlier moves that brought this
    /// identity to its source. Retire those undo records with it, including
    /// any overwritten target. Leave later operations and file data pending.
    /// `next` is the slot just vacated by `record` in the ordered log.
    fn commitMetadataRecord(self: *Self, record: *PendingMetadata, next: *usize) u64 {
        self.markMetadataDurable(record);
        const id = switch (record.kind) {
            .rename => |move| move.file_id,
            else => return 1,
        };
        const limit = next.*;
        var i: usize = 0;
        while (i < next.*) {
            const earlier = &self.pending_metadata.items[i];
            const required = switch (earlier.kind) {
                .create => |created| created == id,
                .rename => |move| move.file_id == id,
                else => false,
            };
            if (!required) {
                i += 1;
                continue;
            }
            self.markMetadataDurable(earlier);
            var removed = self.pending_metadata.orderedRemove(i);
            removed.deinit(self.world.allocator);
            next.* -= 1;
        }
        return 1 + limit - next.*;
    }

    /// A directory is removed only once empty, so making its removal durable
    /// makes the earlier changes that emptied it durable too, as a journaling
    /// filesystem orders them. Changes after the removal belong to a directory
    /// recreated at the same path and still wait for their own sync.
    fn commitMetadataUnder(self: *Self, path: []const u8, removal_op_id: u64) u64 {
        var committed: u64 = 0;
        var index: usize = 0;
        while (index < self.pending_metadata.items.len) {
            const pending = &self.pending_metadata.items[index];
            const inside = isWithin(path, pending.dir) or
                (if (pending.other_dir) |other| isWithin(path, other) else false);
            if (!inside or pending.op_id > removal_op_id) {
                index += 1;
                continue;
            }
            var removed = self.pending_metadata.orderedRemove(index);
            committed += self.commitMetadataRecord(&removed, &index);
            removed.deinit(self.world.allocator);
        }
        return committed;
    }

    fn isWithin(directory: []const u8, path: []const u8) bool {
        return std.mem.eql(u8, directory, path) or isDescendant(directory, path);
    }

    fn markPendingMetadataDirSynced(pending: *PendingMetadata, dir: []const u8) bool {
        var matched = false;
        if (std.mem.eql(u8, pending.dir, dir)) {
            pending.dir_synced = true;
            matched = true;
        }
        if (pending.other_dir) |other_dir| {
            if (std.mem.eql(u8, other_dir, dir)) {
                pending.other_dir_synced = true;
                matched = true;
            }
        }
        return matched;
    }

    fn pendingMetadataSynced(pending: *const PendingMetadata) bool {
        return pending.dir_synced and (pending.other_dir == null or pending.other_dir_synced);
    }

    fn clearPendingMetadata(self: *Self) void {
        for (self.pending_metadata.items) |*pending| pending.deinit(self.world.allocator);
        self.pending_metadata.clearRetainingCapacity();
    }

    fn markMetadataDurable(self: *Self, pending: *PendingMetadata) void {
        if (pending.removedFile()) |removed| {
            if (removed.*) |file| {
                if (self.open_inodes.getPtr(file.inode)) |open| {
                    // Transfer ownership without allocating during sync.
                    open.detached = file;
                    removed.* = null;
                } else self.dropPendingWritesFor(file.id);
            }
        }
        switch (pending.kind) {
            .create => |id| {
                if (self.findFileById(id)) |file| file.metadata_durable = true;
            },
            .create_dir => |id| {
                if (self.findDirectoryIndexById(id)) |index| {
                    self.directories.items[index].metadata_durable = true;
                }
            },
            .delete, .delete_dir => {},
            .rename => |rename_undo| {
                if (self.findFileById(rename_undo.file_id)) |file| file.metadata_durable = true;
            },
        }
    }

    fn directChildName(base: []const u8, path: []const u8) ?[]const u8 {
        const relative = if (std.mem.eql(u8, base, "."))
            path
        else relative: {
            if (!std.mem.startsWith(u8, path, base)) return null;
            if (path.len <= base.len or path[base.len] != '/') return null;
            break :relative path[base.len + 1 ..];
        };
        if (relative.len == 0 or std.mem.indexOfScalar(u8, relative, '/') != null) return null;
        return relative;
    }

    fn isDescendant(parent: []const u8, path: []const u8) bool {
        return std.mem.startsWith(u8, path, parent) and
            path.len > parent.len and
            path[parent.len] == '/';
    }

    fn cloneFile(self: *Self, source: *const File) DiskError!File {
        const path = try self.world.allocator.dupe(u8, source.path);
        var cloned: File = .{
            .id = source.id,
            .inode = source.inode,
            .path = path,
            .len = source.len,
            .mtime_ns = source.mtime_ns,
            .atime_ns = source.atime_ns,
            .mode = source.mode,
            .metadata_durable = source.metadata_durable,
        };
        errdefer cloned.deinit(self.world.allocator);

        for (source.sectors.items) |source_sector| {
            const bytes = try self.world.allocator.dupe(u8, source_sector.bytes);
            errdefer self.world.allocator.free(bytes);
            try cloned.sectors.append(self.world.allocator, .{
                .index = source_sector.index,
                .bytes = bytes,
                .corrupt = source_sector.corrupt,
                .corrupt_at_op = source_sector.corrupt_at_op,
            });
        }
        return cloned;
    }

    fn clonePendingMetadata(self: *Self, source: *const PendingMetadata) DiskError!PendingMetadata {
        const dir = try self.world.allocator.dupe(u8, source.dir);
        errdefer self.world.allocator.free(dir);
        const other_dir = if (source.other_dir) |path|
            try self.world.allocator.dupe(u8, path)
        else
            null;
        errdefer if (other_dir) |path| self.world.allocator.free(path);

        const kind: PendingMetadata.Kind = switch (source.kind) {
            .create => |id| .{ .create = id },
            .create_dir => |id| .{ .create_dir = id },
            .delete => |deleted| .{ .delete = if (deleted) |*file|
                try self.cloneFile(file)
            else
                null },
            .delete_dir => |deleted| .{ .delete_dir = if (deleted) |directory| .{
                .id = directory.id,
                .path = try self.world.allocator.dupe(u8, directory.path),
                .mtime_ns = directory.mtime_ns,
                .atime_ns = directory.atime_ns,
                .mode = directory.mode,
                .metadata_durable = directory.metadata_durable,
            } else null },
            .rename => |*rename_undo| .{ .rename = try self.cloneRenameUndo(rename_undo) },
        };
        return .{
            .op_id = source.op_id,
            .dir = dir,
            .other_dir = other_dir,
            .dir_synced = source.dir_synced,
            .other_dir_synced = source.other_dir_synced,
            .kind = kind,
        };
    }

    fn cloneRenameUndo(self: *Self, source: *const PendingMetadata.RenameUndo) DiskError!PendingMetadata.RenameUndo {
        const old_path = if (source.old_path) |path|
            try self.world.allocator.dupe(u8, path)
        else
            null;
        errdefer if (old_path) |path| self.world.allocator.free(path);
        const replaced = if (source.replaced) |*file|
            try self.cloneFile(file)
        else
            null;
        return .{
            .file_id = source.file_id,
            .old_path = old_path,
            .replaced = replaced,
        };
    }

    fn directoryInode(id: DirId) u64 {
        return std.math.maxInt(u64) - id;
    }

    /// Apply one data operation to a file's durable media.
    fn applyPendingToFile(self: *Self, file: *File, pending: *const PendingWrite) DiskError!void {
        switch (pending.op) {
            .write => |write_op| {
                try self.writeBytes(file, pending.op_id, write_op.offset, write_op.bytes);
                file.len = pending.lengthAfter(file.len);
            },
            .set_length => |len| {
                self.truncateFile(file, len);
                file.len = len;
            },
        }
    }

    fn findSector(_: *Self, file: *File, index: u64) ?*Sector {
        for (file.sectors.items) |*sector| {
            if (sector.index == index) return sector;
        }
        return null;
    }

    fn getOrCreateSector(self: *Self, file: *File, index: u64) DiskError!*Sector {
        if (self.findSector(file, index)) |sector| return sector;

        const bytes = try self.world.allocator.alloc(u8, @intCast(self.options.sector_size));
        errdefer self.world.allocator.free(bytes);
        @memset(bytes, 0);

        try file.sectors.append(self.world.allocator, .{
            .index = index,
            .bytes = bytes,
        });
        return &file.sectors.items[file.sectors.items.len - 1];
    }

    fn readSectors(self: *Self, file: *File, offset: u64, buffer: []u8) DiskError!void {
        var remaining = buffer;
        var sector_index = offset / self.options.sector_size;
        const sector_size: usize = @intCast(self.options.sector_size);

        while (remaining.len > 0) {
            if (self.findSector(file, sector_index)) |sector| {
                @memcpy(remaining[0..sector_size], sector.bytes);
            }
            remaining = remaining[sector_size..];
            sector_index += 1;
        }
    }

    fn readBytes(self: *Self, file: *File, offset: u64, buffer: []u8) DiskError!void {
        var remaining = buffer;
        var cursor = offset;
        const sector_size: usize = @intCast(self.options.sector_size);

        while (remaining.len > 0) {
            const sector_index = cursor / self.options.sector_size;
            const sector_offset: usize = @intCast(cursor % self.options.sector_size);
            const readable = @min(sector_size - sector_offset, remaining.len);
            if (self.findSector(file, sector_index)) |sector| {
                @memcpy(remaining[0..readable], sector.bytes[sector_offset..][0..readable]);
            }
            remaining = remaining[readable..];
            cursor += readable;
        }
    }

    /// Damage the part of `buffer` that reads corrupt media: every byte of
    /// a corrupt sector that the read returns, at its own position. Returns
    /// whether anything was damaged.
    fn damageCorruptSectors(self: *Self, file: *File, offset: u64, buffer: []u8) bool {
        var damaged = false;
        var remaining = buffer;
        var cursor = offset;
        const sector_size: usize = @intCast(self.options.sector_size);

        while (remaining.len > 0) {
            const sector_index = cursor / self.options.sector_size;
            const sector_offset: usize = @intCast(cursor % self.options.sector_size);
            const readable = @min(sector_size - sector_offset, remaining.len);
            if (self.findSector(file, sector_index)) |sector| {
                if (sector.corrupt and !self.pendingReplacesSector(file.id, sector)) {
                    for (remaining[0..readable]) |*byte| byte.* ^= 0xff;
                    damaged = true;
                }
            }
            remaining = remaining[readable..];
            cursor += readable;
        }

        return damaged;
    }

    /// Whether an operation issued after the corruption and still pending
    /// hides the whole sector: a write covering it, or a length change that
    /// removed it.
    fn pendingReplacesSector(self: *const Self, file_id: FileId, sector: *const Sector) bool {
        const sector_start = sector.index * self.options.sector_size;
        const sector_end = sector_start + self.options.sector_size;
        for (self.pending_writes.items) |*pending| {
            if (pending.file_id != file_id or pending.op_id < sector.corrupt_at_op) continue;
            switch (pending.op) {
                .write => |write_op| if (write_op.offset <= sector_start and
                    write_op.offset + write_op.bytes.len >= sector_end) return true,
                .set_length => |len| if (len <= sector_start) return true,
            }
        }
        return false;
    }

    /// Whether growing an existing or new file fits the capacity limit.
    fn hasSpaceFor(self: *Self, existing: ?*File, new_len: u64) bool {
        const capacity = self.faults.capacity_bytes orelse return true;
        const old_len = if (existing) |file| self.visibleLengthOf(file) else 0;
        if (new_len <= old_len) return true;
        const growth = self.allocatedSize(new_len) - self.allocatedSize(old_len);
        return self.usedBytes() +| growth <= capacity;
    }

    fn usedBytes(self: *Self) u64 {
        var used: u64 = 0;
        for (self.files.items) |*file| {
            used +|= self.allocatedSize(self.visibleLengthOf(file));
        }
        // Removed files still occupy space until their last close.
        for (self.pending_metadata.items) |*pending| {
            const removed = pending.removedFile() orelse continue;
            if (removed.*) |*file| {
                if (self.open_inodes.contains(file.inode)) used +|= self.allocatedSize(self.visibleLengthOf(file));
            }
        }
        var opened = self.open_inodes.valueIterator();
        while (opened.next()) |entry| {
            if (entry.detached) |*file| used +|= self.allocatedSize(self.visibleLengthOf(file));
        }
        return used;
    }

    fn allocatedSize(self: *const Self, len: u64) u64 {
        const sector_size = self.options.sector_size;
        const sectors = std.math.divCeil(u64, len, sector_size) catch unreachable;
        return sectors *| sector_size;
    }

    fn visibleLength(self: *Self, path: []const u8) ?u64 {
        const file = self.findFile(path) orelse return null;
        return self.visibleLengthOf(file);
    }

    /// Durable length with the identity's pending operations applied in
    /// order.
    fn visibleLengthOf(self: *const Self, file: *const File) u64 {
        var len = file.len;
        for (self.pending_writes.items) |*pending| {
            if (pending.file_id == file.id) len = pending.lengthAfter(len);
        }
        return len;
    }

    /// Lay the identity's pending operations over durable bytes in issue
    /// order: writes copy their overlap and length changes zero everything
    /// from the new end.
    fn overlayPendingWrites(self: *Self, file_id: FileId, offset: u64, buffer: []u8) void {
        const read_start = offset;
        const read_end = read_start + buffer.len;

        for (self.pending_writes.items) |*pending| {
            if (pending.file_id != file_id) continue;
            switch (pending.op) {
                .write => |write_op| {
                    const write_start = write_op.offset;
                    const write_end = write_start + write_op.bytes.len;
                    const overlap_start = @max(read_start, write_start);
                    const overlap_end = @min(read_end, write_end);
                    if (overlap_start >= overlap_end) continue;

                    const dst_start: usize = @intCast(overlap_start - read_start);
                    const src_start: usize = @intCast(overlap_start - write_start);
                    const overlap_len: usize = @intCast(overlap_end - overlap_start);
                    @memcpy(
                        buffer[dst_start..][0..overlap_len],
                        write_op.bytes[src_start..][0..overlap_len],
                    );
                },
                .set_length => |len| {
                    if (len >= read_end) continue;
                    const zero_start: usize = @intCast(@max(len, read_start) - read_start);
                    @memset(buffer[zero_start..], 0);
                },
            }
        }
    }

    /// `op_id` is the operation that issued these bytes. Rewriting a whole
    /// sector after it was corrupted replaces the damaged media.
    fn writeBytes(self: *Self, file: *File, op_id: u64, offset: u64, bytes: []const u8) DiskError!void {
        var remaining = bytes;
        var cursor = offset;
        const sector_size: usize = @intCast(self.options.sector_size);

        while (remaining.len > 0) {
            const sector_index = cursor / self.options.sector_size;
            const sector_offset: usize = @intCast(cursor % self.options.sector_size);
            const writable = @min(sector_size - sector_offset, remaining.len);
            const sector = try self.getOrCreateSector(file, sector_index);
            @memcpy(sector.bytes[sector_offset..][0..writable], remaining[0..writable]);
            if (writable == sector_size and op_id >= sector.corrupt_at_op) sector.corrupt = false;
            remaining = remaining[writable..];
            cursor += writable;
        }
    }

    fn truncateFile(self: *Self, file: *File, len: u64) void {
        const sector_size = self.options.sector_size;
        const keep_sector_count = if (len == 0) 0 else (len - 1) / sector_size + 1;

        var index: usize = 0;
        while (index < file.sectors.items.len) {
            if (file.sectors.items[index].index < keep_sector_count) {
                index += 1;
                continue;
            }
            var sector = file.sectors.orderedRemove(index);
            sector.deinit(self.world.allocator);
        }

        if (len > 0 and len % sector_size != 0) {
            const last_sector_index = len / sector_size;
            const keep_bytes: usize = @intCast(len % sector_size);
            if (self.findSector(file, last_sector_index)) |sector| {
                @memset(sector.bytes[keep_bytes..], 0);
            }
        }
    }

    fn endOffset(offset: u64, len: usize) DiskError!u64 {
        const len_u64: u64 = @intCast(len);
        if (std.math.maxInt(u64) - offset < len_u64) return error.InvalidRange;
        return offset + len_u64;
    }

    fn recordCrashWrite(
        self: *Self,
        pending: *const PendingWrite,
        result: []const u8,
        /// Bytes a torn write landed; null for every other result.
        torn_len: ?usize,
    ) DiskError!void {
        switch (pending.op) {
            .write => |write_op| {
                const fields = [_]world_module.TraceField{
                    traceField("op", .{ .uint = pending.op_id }),
                    traceField("path", .{ .text = pending.path }),
                    traceField("offset", .{ .uint = write_op.offset }),
                    traceField("len", .{ .uint = @intCast(write_op.bytes.len) }),
                    traceField("result", .{ .literal = result }),
                    traceField("landed_len", .{ .uint = @intCast(torn_len orelse 0) }),
                };
                try self.recordDiskFields("disk.crash_write", fields[0..if (torn_len != null) 6 else 5]);
            },
            .set_length => |len| try self.recordDiskFields("disk.crash_set_length", &.{
                traceField("op", .{ .uint = pending.op_id }),
                traceField("path", .{ .text = pending.path }),
                traceField("len", .{ .uint = len }),
                traceField("result", .{ .literal = result }),
            }),
        }
    }

    fn recordCrashMetadata(
        self: *Self,
        pending: *const PendingMetadata,
        result: []const u8,
    ) DiskError!void {
        try self.recordDiskFields("disk.crash_metadata", &.{
            traceField("op", .{ .uint = pending.op_id }),
            traceField("dir", .{ .text = pending.dir }),
            traceField("kind", .{ .literal = @tagName(pending.kind) }),
            traceField("result", .{ .literal = result }),
        });
    }

    fn recordPathOp(
        self: *Self,
        name: []const u8,
        op_id: u64,
        path: []const u8,
        status: []const u8,
        latency_ns: clock_module.Duration,
    ) DiskError!void {
        try self.recordDiskFields(name, &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = path }),
            traceField("status", .{ .literal = status }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn recordMetadataOp(
        self: *Self,
        name: []const u8,
        op_id: u64,
        path: []const u8,
        len: u64,
        status: []const u8,
        latency_ns: clock_module.Duration,
    ) DiskError!void {
        try self.recordDiskFields(name, &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = path }),
            traceField("len", .{ .uint = len }),
            traceField("status", .{ .literal = status }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    fn recordLifecycleOp(
        self: *Self,
        name: []const u8,
        op_id: u64,
        path: []const u8,
        new_path: ?[]const u8,
        status: []const u8,
        latency_ns: clock_module.Duration,
    ) DiskError!void {
        if (new_path) |renamed_to| {
            try self.recordDiskFields(name, &.{
                traceField("op", .{ .uint = op_id }),
                traceField("path", .{ .text = path }),
                traceField("new_path", .{ .text = renamed_to }),
                traceField("status", .{ .literal = status }),
                traceField("latency_ns", .{ .uint = latency_ns }),
            });
        } else {
            try self.recordDiskFields(name, &.{
                traceField("op", .{ .uint = op_id }),
                traceField("path", .{ .text = path }),
                traceField("status", .{ .literal = status }),
                traceField("latency_ns", .{ .uint = latency_ns }),
            });
        }
    }

    fn recordRangeOp(
        self: *Self,
        name: []const u8,
        op_id: u64,
        path: []const u8,
        offset: u64,
        len: usize,
        status: []const u8,
        latency_ns: clock_module.Duration,
    ) DiskError!void {
        try self.recordDiskFields(name, &.{
            traceField("op", .{ .uint = op_id }),
            traceField("path", .{ .text = path }),
            traceField("offset", .{ .uint = offset }),
            traceField("len", .{ .uint = @intCast(len) }),
            traceField("status", .{ .literal = status }),
            traceField("latency_ns", .{ .uint = latency_ns }),
        });
    }

    const disk_vtable: Disk.VTable = .{
        .inspect = inspectEntry,
        .read = diskRead,
        .write = diskWrite,
        .sync = diskSync,
        .sync_dir = diskSyncDir,
        .stat = diskStat,
        .read_some = diskReadSome,
        .set_length = diskSetLength,
        .delete = diskDelete,
        .rename = diskRename,
        .create_dir = diskCreateDir,
        .stat_dir = diskStatDir,
        .read_dir = diskReadDir,
        .set_times = diskSetTimes,
        .delete_dir = diskDeleteDir,
        .set_mode = diskSetMode,
    };

    const control_vtable: DiskControl.VTable = .{
        .set_faults = controlSetFaults,
        .corrupt_sector = controlCorruptSector,
        .crash = controlCrash,
        .crash_after_ops = controlCrashAfterOps,
        .disarm_crash = controlDisarmCrash,
        .restart = controlRestart,
        .disk = controlDisk,
        .crash_after_ops_tracked = controlCrashAfterOpsTracked,
        .disarm_tracked_crash = controlDisarmTrackedCrash,
        .set_crash_profile = controlSetCrashProfile,
    };

    fn fromOpaque(ptr: *anyopaque) *Self {
        return @ptrCast(@alignCast(ptr));
    }

    fn inspectEntry(ptr: *anyopaque, inode: u64) ?Disk.Snapshot {
        const self = fromOpaque(ptr);
        if (self.crashed) return null;
        for (self.directories.items) |directory| {
            if (directoryInode(directory.id) != inode) continue;
            return .{ .path = directory.path, .inode = inode, .size = 0, .mtime_ns = directory.mtime_ns, .atime_ns = directory.atime_ns, .mode = directory.mode };
        }
        return inspectFile(self, inode);
    }

    fn inspectFile(self: *Self, inode: u64) ?Disk.Snapshot {
        const linked = self.findLinked(inode);
        const file = linked orelse self.findUnlinked(inode) orelse return null;
        return .{
            .path = file.path,
            .inode = inode,
            .size = self.visibleLengthOf(file),
            .mtime_ns = file.mtime_ns,
            .atime_ns = file.atime_ns,
            .mode = file.mode,
            .linked = linked != null,
        };
    }

    fn diskRead(ptr: *anyopaque, options: Disk.Read) DiskError!void {
        try fromOpaque(ptr).read(options, null);
    }

    fn diskWrite(ptr: *anyopaque, options: Disk.Write) DiskError!void {
        try fromOpaque(ptr).write(options, null);
    }

    fn diskSync(ptr: *anyopaque, options: Disk.Sync) DiskError!void {
        try fromOpaque(ptr).sync(options, null);
    }

    fn diskSyncDir(ptr: *anyopaque, options: Disk.SyncDir) DiskError!void {
        try fromOpaque(ptr).syncDir(options);
    }

    fn diskSetTimes(ptr: *anyopaque, options: Disk.SetTimes) DiskError!void {
        try fromOpaque(ptr).setTimes(options, null);
    }

    fn diskDeleteDir(ptr: *anyopaque, options: Disk.DeleteDir) DiskError!void {
        try fromOpaque(ptr).deleteDir(options);
    }

    fn diskSetMode(ptr: *anyopaque, options: Disk.SetMode) DiskError!void {
        try fromOpaque(ptr).setMode(options, null);
    }

    fn diskStat(ptr: *anyopaque, options: Disk.Stat) DiskError!Disk.StatResult {
        return try fromOpaque(ptr).stat(options);
    }

    fn diskReadSome(ptr: *anyopaque, options: Disk.ReadSome) DiskError!usize {
        return try fromOpaque(ptr).readSome(options);
    }

    fn diskSetLength(ptr: *anyopaque, options: Disk.SetLength) DiskError!void {
        try fromOpaque(ptr).setLength(options, null);
    }

    fn diskDelete(ptr: *anyopaque, options: Disk.Delete) DiskError!void {
        try fromOpaque(ptr).delete(options);
    }

    fn diskRename(ptr: *anyopaque, options: Disk.Rename) DiskError!void {
        try fromOpaque(ptr).rename(options);
    }

    fn diskCreateDir(ptr: *anyopaque, options: Disk.CreateDir) DiskError!void {
        try fromOpaque(ptr).createDir(options);
    }

    fn diskStatDir(ptr: *anyopaque, options: Disk.StatDir) DiskError!Disk.StatDirResult {
        return try fromOpaque(ptr).statDir(options);
    }

    fn diskReadDir(ptr: *anyopaque, options: Disk.ReadDir) DiskError!Disk.DirList {
        return try fromOpaque(ptr).readDir(options);
    }

    fn controlSetFaults(ptr: *anyopaque, faults: DiskFaultOptions) DiskError!void {
        try fromOpaque(ptr).setFaults(faults);
    }

    fn controlSetCrashProfile(ptr: *anyopaque, profile: model.CrashProfile) DiskError!void {
        try fromOpaque(ptr).setCrashProfile(profile);
    }

    fn controlCorruptSector(ptr: *anyopaque, path: []const u8, offset: u64) DiskError!void {
        try fromOpaque(ptr).corruptSector(path, offset);
    }

    fn controlCrash(ptr: *anyopaque) DiskError!void {
        try fromOpaque(ptr).crash(.{});
    }

    fn controlCrashAfterOps(ptr: *anyopaque, ops: u64) DiskError!void {
        try fromOpaque(ptr).crashAfterOps(ops);
    }

    fn controlDisarmCrash(ptr: *anyopaque) DiskError!bool {
        return fromOpaque(ptr).disarmCrash();
    }

    fn controlCrashAfterOpsTracked(ptr: *anyopaque, ops: u64, trigger: *DiskControl.CrashTrigger) DiskError!void {
        try fromOpaque(ptr).armCrash(ops, trigger);
    }

    fn controlDisarmTrackedCrash(ptr: *anyopaque, trigger: *DiskControl.CrashTrigger) DiskError!bool {
        const self = fromOpaque(ptr);
        if (self.armed_crash_trigger != trigger) return false;
        return try self.disarmCrash();
    }

    fn controlRestart(ptr: *anyopaque) DiskError!void {
        try fromOpaque(ptr).restart(.{});
    }

    fn controlDisk(ptr: *anyopaque) Disk {
        return fromOpaque(ptr).disk();
    }
};
