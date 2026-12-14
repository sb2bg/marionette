//! Deterministic network subsystem root.
//!
//! Assembles public handles and options from the focused endpoint, control,
//! and simulation modules in this directory.

const control = @import("control.zig");
const endpoint = @import("endpoint.zig");
const faults = @import("faults.zig");
const sim = @import("sim.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");

pub const AnyNetworkControl = control.AnyNetworkControl;
pub const AddressModel = types.AddressModel;
pub const DegradeOptions = faults.DegradeOptions;
pub const Fault = faults.Fault;
pub const FaultKind = faults.FaultKind;
pub const FaultMode = faults.FaultMode;
pub const FaultOptions = faults.FaultOptions;
pub const Semantics = types.Semantics;
pub const TcpOptions = types.TcpOptions;
pub const UdpOptions = types.UdpOptions;
pub const TimingProfile = types.TimingProfile;
pub const network_semantic_version = types.network_semantic_version;
pub const Endpoint = endpoint.Endpoint;
pub const requireValuePayload = endpoint.requireValuePayload;
pub const containsBorrowedMemory = endpoint.containsBorrowedMemory;
pub const NetworkClogOptions = types.NetworkClogOptions;
pub const NetworkError = types.NetworkError;
pub const NetworkLatencyOptions = types.NetworkLatencyOptions;
pub const NetworkLossOptions = types.NetworkLossOptions;
pub const NetworkPartitionDynamicsOptions = types.NetworkPartitionDynamicsOptions;
pub const NodeId = types.NodeId;
pub const SimNetworkOptions = types.SimNetworkOptions;
pub const StorageLayout = types.StorageLayout;

/// Internal composition hooks for Marionette's world, I/O backend, and
/// production environment.
pub const internal = struct {
    pub const NetworkFaultOptions = types.NetworkFaultOptions;
    pub const StreamWaitObserver = sim.StreamWaitObserver;

    pub const endpointFromControl = sim.endpointFromControl;
    pub const faultEvolutionParticipantFromControl = control.internal.faultEvolutionParticipant;
    pub const initSimControl = sim.initSimControl;
    pub const processCountFromControl = sim.processCountFromControl;
    pub const tcpEngineFromControl = sim.tcpEngineFromControl;
    pub const attachSocketNotifierFromControl = sim.attachSocketNotifierFromControl;
    pub const resolveName = sim.resolveName;
    pub const settleDuePackets = sim.settleDuePackets;
    pub const nextEssentialEventAtFromControl = control.internal.nextEssentialEventAt;
    pub const TcpEngine = tcp.Engine;
    pub const UdpEngine = @import("udp.zig").Engine;
    pub const udpEngineFromControl = sim.udpEngineFromControl;
    pub const sameFamily = @import("fabric.zig").sameFamily;
    pub const isUnspecified = @import("fabric.zig").isUnspecified;
    pub const SocketNotifier = @import("fabric.zig").Notifier;
    pub const ephemeral_port_min = @import("fabric.zig").ephemeral_port_min;
    pub const attachStreamWaitObserverFromControl = sim.attachStreamWaitObserverFromControl;
};

test {
    _ = @import("tests.zig");
    _ = @import("faults.zig");
    _ = @import("tcp.zig");
    _ = @import("netstat_trace.zig");
}
