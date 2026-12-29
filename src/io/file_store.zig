//! Inode metadata for one storage domain. Keep identities stable while
//! operations suspend and re-resolve them against disk truth after a crash.
const std = @import("std");
const Io = std.Io;
const Backend = @import("backend.zig").Backend;
const disk_module = @import("../disk/root.zig");
const Disk = disk_module.Disk;
const FileStore = @This();

files: std.ArrayList(*FileMeta) = .empty,
/// Inodes that a Unix socket bind created. The kind belongs to the
/// inode, not to a path's cached entry, so a crash that brings back a
/// socket at a path some other file took keeps it a socket.
socket_inodes: std.AutoHashMapUnmanaged(u64, void) = .empty,

pub fn deinit(self: *FileStore, allocator: std.mem.Allocator) void {
    for (self.files.items) |meta| {
        meta.deinit(allocator);
        allocator.destroy(meta);
    }
    self.files.deinit(allocator);
    self.socket_inodes.deinit(allocator);
}

pub const FileMeta = struct {
    path: []u8,
    // Keep disk identities unsigned until the std.Io boundary. Win64
    // represents the same 64 bits with a signed INode.
    inode: u64,
    len: u64 = 0,
    mtime: Io.Timestamp = .zero,
    atime: Io.Timestamp = .zero,
    mode: ?u32 = null,
    deleted: bool = false,
    /// Still accessible through open descriptions, but no longer by name.
    unlinked: bool = false,
    /// Set when a disk crash invalidates cached state. Length, timestamps,
    /// and permissions are re-derived from disk truth on next touch.
    stale: bool = false,

    pub fn fileIo(meta: *const FileMeta, disk: Disk) disk_module.SimDisk.FileIo {
        return .{ .disk = disk, .inode = meta.inode };
    }

    pub fn refresh(meta: *FileMeta, disk: Disk) void {
        if (meta.stale) return; // Crash recovery rediscovery retains its existing contract.
        if (disk.vtable.inspect) |inspect| {
            if (inspect(disk.ptr, meta.inode)) |snapshot| {
                meta.unlinked = !snapshot.linked;
                meta.len = snapshot.size;
                meta.mtime = Io.Timestamp.fromNanoseconds(@intCast(snapshot.mtime_ns));
                meta.atime = Io.Timestamp.fromNanoseconds(@intCast(snapshot.atime_ns));
                meta.mode = snapshot.mode;
            } else {
                meta.deleted = true;
                meta.len = 0;
            }
        }
    }

    pub fn currentPath(meta: *const FileMeta, disk: Disk) []const u8 {
        if (disk.vtable.inspect) |inspect| {
            if (inspect(disk.ptr, meta.inode)) |snapshot| return snapshot.path;
        }
        return meta.path;
    }

    fn deinit(self: *FileMeta, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const FileMetaRename = struct {
    entry: ?Entry = null,
    replaced: ?usize = null,

    pub const Entry = struct {
        index: usize,
        path: []u8,
    };

    pub fn commit(prepared: *FileMetaRename, backend: *Backend) void {
        if (prepared.replaced) |index| backend.fileStore().unlink(backend.disk, index);
        if (prepared.entry) |entry| {
            const meta = backend.fileStore().files.items[entry.index];
            backend.allocator.free(meta.path);
            meta.path = entry.path;
        }
        prepared.entry = null;
    }

    pub fn deinit(self: *FileMetaRename, allocator: std.mem.Allocator) void {
        if (self.entry) |entry| allocator.free(entry.path);
        self.* = undefined;
    }
};

pub fn find(self: *FileStore, disk: Disk, path: []const u8) ?usize {
    for (self.files.items, 0..) |file_meta, index| {
        // A pre-crash name must never shadow a live identity, particularly
        // when a rename has since replaced the file at that name.
        if (file_meta.stale) continue;
        file_meta.refresh(disk);
        if (file_meta.deleted or file_meta.unlinked) continue;
        if (std.mem.eql(u8, file_meta.currentPath(disk), path)) return index;
    }
    return null;
}

/// Reuse pre-crash storage only after a fresh stat and a second check
/// for an entry published by another opener during disk latency.
fn staleEntry(self: *FileStore, path: []const u8) ?usize {
    for (self.files.items, 0..) |file_meta, index| {
        if (file_meta.stale and std.mem.eql(u8, file_meta.path, path)) return index;
    }
    return null;
}

/// Publish only complete identities. The stat that supplies this inode can
/// suspend while other tasks refresh the entire cache.
pub fn create(self: *FileStore, allocator: std.mem.Allocator, path: []const u8, stat: Disk.StatResult) std.mem.Allocator.Error!usize {
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);

    // Keep tombstones allocated: a disk operation that started before a
    // delete may still hold this identity when it resumes.
    const file_meta = try allocator.create(FileMeta);
    errdefer allocator.destroy(file_meta);
    file_meta.* = .{
        .path = owned_path,
        .inode = stat.inode,
        .len = stat.size,
    };
    try self.files.append(allocator, file_meta);
    return self.files.items.len - 1;
}

pub fn unlink(self: *FileStore, disk: Disk, index: usize) void {
    const meta = self.files.items[index];
    if (disk.vtable.inspect != null) return meta.refresh(disk);
    meta.deleted = true;
    meta.len = 0;
}

/// The caller holds a lease or reservation on this path. After a crash
/// the disk determines which identity and attributes survived.
pub fn discover(backend: *Backend, path: []const u8) disk_module.DiskError!?usize {
    const store = backend.fileStore();
    if (store.find(backend.disk, path)) |index| return index;
    const stat = backend.disk.stat(.{ .path = path }) catch |err| switch (err) {
        error.FileNotFound, error.DiskUnavailable => return null,
        else => return err,
    };
    if (store.find(backend.disk, path)) |index| return index;
    const index = store.staleEntry(path) orelse try store.create(backend.allocator, path, stat);
    const meta = store.files.items[index];
    meta.stale = false;
    meta.deleted = false;
    meta.unlinked = false;
    meta.len = stat.size;
    meta.inode = stat.inode;
    meta.refresh(backend.disk);
    return index;
}

/// Whether `meta` is a socket file, which stats as a socket and cannot
/// be opened.
pub fn isSocketFile(self: *FileStore, meta: *const FileMeta) bool {
    return self.socket_inodes.contains(meta.inode);
}

pub fn markSocketInode(self: *FileStore, allocator: std.mem.Allocator, inode: u64) std.mem.Allocator.Error!void {
    try self.socket_inodes.put(allocator, inode, {});
}

/// A new regular file holds `inode`; a disk that reuses inode numbers,
/// such as one whose crash rolled back a socket's creation, must not
/// make it a socket.
pub fn clearSocketInode(self: *FileStore, inode: u64) void {
    _ = self.socket_inodes.remove(inode);
}

pub fn prepareRename(backend: *Backend, old_path: []const u8, new_path: []const u8) std.mem.Allocator.Error!FileMetaRename {
    const index = backend.fileStore().find(backend.disk, old_path) orelse return .{};
    return .{
        .entry = .{ .index = index, .path = try backend.allocator.dupe(u8, new_path) },
        .replaced = backend.fileStore().find(backend.disk, new_path),
    };
}
