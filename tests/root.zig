//! Test suite entry point.

pub const net_differential = @import("net_differential.zig");
pub const trace_summary = @import("trace_summary.zig");

test {
    _ = @import("regressions_070.zig");
}

test {
    _ = @import("replay_capsule.zig");
}

test {
    _ = @import("reduction_explanation.zig");
}

test {
    _ = @import("compatibility_072.zig");
}

test {
    _ = @import("campaign.zig");
}

test {
    _ = @import("step_budget.zig");
}

test {
    _ = @import("fault_coverage.zig");
}

test {
    _ = @import("regressions_081.zig");
}

test {
    _ = @import("regressions_082.zig");
}

test {
    _ = @import("crash_points.zig");
}

test {
    _ = @import("storage_083.zig");
}

test {
    _ = @import("network_tcp.zig");
    _ = @import("network_udp.zig");
}

test {
    _ = @import("network_deadlines_090.zig");
    _ = @import("harness_api.zig");
}

test {
    _ = @import("diagnostics_010.zig");
    _ = @import("release_review_010.zig");
    _ = @import("regressions_011.zig");
    _ = @import("regressions_012.zig");
    _ = @import("endpoint_histories_012.zig");
}

test {
    _ = @import("storage_domains_011.zig");
    _ = @import("testing_seeds.zig");
    _ = @import("histories.zig");
    _ = @import("disk_histories.zig");
    _ = @import("filesystem_0131.zig");
}

test {
    _ = @import("model_fidelity_011.zig");
}

test {
    if (@import("marionette").process.supported) {
        _ = @import("processes.zig");
        _ = @import("process_lifetime_012.zig");
        _ = @import("descriptor_histories.zig");
    }
}

test {
    _ = @import("fuzz_input.zig");
}

test {
    _ = @import("reachability.zig");
}

test {
    _ = @import("clocks.zig");
    _ = @import("clock_histories.zig");
}
