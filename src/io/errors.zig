//! Translation from Marionette disk fault errors to `std.Io` error vocabularies.

const std = @import("std");
const disk_module = @import("../disk/root.zig");
const Io = std.Io;

pub fn mapDiskReadError(err: disk_module.DiskError) Io.File.ReadPositionalError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.InputOutput,
    };
}

pub fn mapDiskWriteError(err: disk_module.DiskError) Io.File.WritePositionalError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        error.NoSpaceLeft => error.NoSpaceLeft,
        else => error.InputOutput,
    };
}

pub fn mapDiskSyncError(err: disk_module.DiskError) Io.File.SyncError {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => error.InputOutput,
    };
}

pub fn mapDiskOpenError(err: disk_module.DiskError) Io.File.OpenError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        error.FileNotFound => error.FileNotFound,
        error.InvalidPath,
        error.InvalidAlignment,
        error.InvalidRange,
        => error.FileNotFound,
        else => error.SystemResources,
    };
}

pub fn mapDiskSetLengthError(err: disk_module.DiskError) Io.File.SetLengthError {
    return switch (err) {
        error.OutOfMemory => error.InputOutput,
        error.Canceled => error.Canceled,
        error.FileNotFound => error.AccessDenied,
        error.InvalidPath,
        error.InvalidAlignment,
        error.InvalidRange,
        => error.AccessDenied,
        // SetLengthError has no NoSpaceLeft; the length cannot be stored.
        error.NoSpaceLeft => error.FileTooBig,
        else => error.InputOutput,
    };
}

pub fn mapDiskSetPermissionsError(err: disk_module.DiskError) Io.File.SetPermissionsError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.DiskCrashed => error.ReadOnlyFileSystem,
        else => error.Unexpected,
    };
}

pub fn mapDiskSetTimesError(err: disk_module.DiskError) Io.File.SetTimestampsError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.DiskCrashed => error.ReadOnlyFileSystem,
        else => error.Unexpected,
    };
}

pub fn mapDiskDeleteDirError(err: disk_module.DiskError) Io.Dir.DeleteDirError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        error.FileNotFound, error.InvalidPath => error.FileNotFound,
        error.DirNotEmpty => error.DirNotEmpty,
        error.NotDir => error.NotDir,
        else => error.FileSystem,
    };
}

pub fn mapDiskDeleteError(err: disk_module.DiskError) Io.Dir.DeleteFileError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        error.FileNotFound => error.FileNotFound,
        error.InvalidPath,
        error.InvalidAlignment,
        error.InvalidRange,
        => error.FileNotFound,
        else => error.FileSystem,
    };
}

pub fn mapDiskRenameError(err: disk_module.DiskError) Io.Dir.RenameError {
    return switch (err) {
        error.OutOfMemory => error.SystemResources,
        error.Canceled => error.Canceled,
        error.FileNotFound => error.FileNotFound,
        error.InvalidPath,
        error.InvalidAlignment,
        error.InvalidRange,
        => error.FileNotFound,
        else => error.HardwareFailure,
    };
}
