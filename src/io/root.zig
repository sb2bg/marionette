//! Marionette's deterministic `std.Io` implementation.

const backend = @import("backend.zig");
const task = @import("task.zig");
const child = @import("child.zig");

pub const Program = child.Program;
pub const Signal = child.Signal;
pub const SignalTarget = child.SignalTarget;
pub const process_supported = child.supported;

/// Internal composition hooks for Marionette's world, scheduler, and backend.
pub const internal = struct {
    pub const FutexWaitResult = backend.FutexWaitResult;
    pub const FutexWaitSet = backend.FutexWaitSet;
    pub const ProcessId = task.ProcessId;
    pub const TaskRuntime = task.TaskRuntime;
    pub const TaskControl = task.TaskControl;
    pub const ProcessTaskControl = task.ProcessTaskControl;
    pub const Backend = backend.Backend;
    pub const ProcessRegistry = backend.ProcessRegistry;
    pub const ProcessRuntime = backend.ProcessRuntime;

    pub const deinitBackendOpaque = backend.deinitBackendOpaque;
    pub const onDiskCrashOpaque = backend.onDiskCrashOpaque;
    pub const deinitProcessRuntimeOpaque = backend.deinitProcessRuntimeOpaque;
    pub const onProcessRuntimeDiskCrashOpaque = backend.onProcessRuntimeDiskCrashOpaque;
    pub const streamWaitObserver = backend.ProcessRuntime.streamWaitObserver;
    pub const socketNotifier = backend.ProcessRuntime.socketNotifier;
};

test {
    _ = backend;
    _ = task;
    _ = child;
    _ = @import("pipe.zig");
    _ = @import("resources.zig");
    _ = @import("tests.zig");
    _ = @import("unix_tests.zig");
    _ = @import("child_tests.zig");
}
