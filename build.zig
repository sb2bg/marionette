const std = @import("std");
const build_support = @import("src/build_support.zig");

pub const TidyPattern = build_support.TidyPattern;
pub const TidyAllow = build_support.TidyAllow;
pub const TidyExecutableOptions = build_support.TidyExecutableOptions;
pub const TidyStepOptions = build_support.TidyStepOptions;

/// Add Marionette's tidy executable to a consuming build.
pub fn addTidyExecutable(
    b: *std.Build,
    options: TidyExecutableOptions,
) *std.Build.Step.Compile {
    const marionette = b.dependencyFromBuildZig(@This(), .{});
    return build_support.addTidyExecutable(
        b,
        marionette.path("src/main_tidy.zig"),
        options,
    );
}

/// Add a tidy run step whose source belongs to the Marionette dependency.
pub fn addTidyStep(
    b: *std.Build,
    options: TidyStepOptions,
) *std.Build.Step.Run {
    const marionette = b.dependencyFromBuildZig(@This(), .{});
    return build_support.addTidyStep(
        b,
        marionette.path("src/main_tidy.zig"),
        options,
    );
}

/// Build options that let a consumer reproduce failures without editing
/// code. Add the returned options to a test or harness module:
///
/// ```zig
/// const repro = @import("marionette").reproOptions(b);
/// tests_module.addOptions("marionette_repro", repro);
/// ```
///
/// It declares `-Dmarionette-seed=<u64>` (rerun one fuzz or campaign seed)
/// and `-Dmarionette-capsule=<path>`, and records the consumer's Git revision
/// as `build_id` (with `-dirty` for uncommitted changes) for
/// `mar.repro.identity`. Call it once per build.
pub fn reproOptions(b: *std.Build) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(?u64, "seed", b.option(u64, "marionette-seed", "Rerun one Marionette fuzz or campaign seed"));
    options.addOption(?[]const u8, "capsule", b.option([]const u8, "marionette-capsule", "Marionette replay capsule to replay"));
    options.addOption([]const u8, "build_id", buildId(b));
    return options;
}

fn buildId(b: *std.Build) []const u8 {
    const base = b.root.root_dir.path orelse ".";
    const root = if (b.root.sub_path.len == 0) base else b.pathJoin(&.{ base, b.root.sub_path });
    var code: u8 = 0;
    const head = b.runAllowFail(&.{ "git", "-C", root, "rev-parse", "HEAD" }, &code, .ignore) catch
        return "unversioned";
    const revision = std.mem.trim(u8, head, " \n\r\t");
    const status = b.runAllowFail(&.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=no" }, &code, .ignore) catch "";
    if (std.mem.trim(u8, status, " \n\r\t").len != 0) return b.fmt("{s}-dirty", .{revision});
    return revision;
}

fn addValidation(
    b: *std.Build,
    module: *std.Build.Module,
    name: []const u8,
    description: []const u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    b.step(name, description).dependOn(&run.step);
    return run;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("marionette", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const release_mod = b.addModule("marionette_release", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .fast,
    });

    // Everything past this point is development-only build graph: tests,
    // examples, validation SUTs, tidy, and release checks. A project that
    // depends on Marionette needs only the modules above, and returning
    // here keeps the lazy validation dependencies from being fetched into
    // consumer projects and keeps their build scripts from running there.
    if (b.pkg_hash.len != 0) return;

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const examples_mod = b.createModule(.{
        .root_source_file = b.path("examples/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    examples_mod.addImport("marionette", mod);

    const example_tests = b.addTest(.{ .root_module = examples_mod });
    const run_example_tests = b.addRunArtifact(example_tests);

    const run_examples_mod = b.createModule(.{
        .root_source_file = b.path("src/main_run.zig"),
        .target = target,
        .optimize = optimize,
    });
    run_examples_mod.addImport("marionette", mod);
    run_examples_mod.addImport("examples", examples_mod);

    const baseline_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/baseline.zig"),
        .target = target,
        .optimize = optimize,
    });
    baseline_mod.addImport("marionette", mod);
    baseline_mod.addImport("examples", examples_mod);
    const baseline = b.addRunArtifact(b.addExecutable(.{
        .name = "marionette-baseline",
        .root_module = baseline_mod,
    }));
    b.step("baseline", "Measure fixed run/reduction workloads and retained trace/tape bytes").dependOn(&baseline.step);
    const check_baseline = b.addRunArtifact(baseline.producer.?);
    check_baseline.addArgs(&.{ "--budget", "benchmarks/budget.json" });
    check_baseline.setCwd(b.path("."));
    b.step("check-baseline", "Fail when baseline trace, tape, decision, or event totals exceed benchmarks/budget.json (10% over v0.10)").dependOn(&check_baseline.step);

    const discovery_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/discovery.zig"),
        .target = target,
        .optimize = optimize,
    });
    discovery_mod.addImport("marionette", mod);
    const discovery = b.addRunArtifact(b.addExecutable(.{ .name = "marionette-discovery", .root_module = discovery_mod }));
    discovery.addPassthruArgs();
    b.step("discovery", "Compare seeded, mutation-guided and bounded publication tests").dependOn(&discovery.step);
    const discovery_tests = b.addRunArtifact(b.addTest(.{ .root_module = discovery_mod }));

    const scaling_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/scaling.zig"),
        .target = target,
        .optimize = optimize,
    });
    scaling_mod.addImport("marionette", mod);
    const scaling = b.addRunArtifact(b.addExecutable(.{ .name = "marionette-scaling", .root_module = scaling_mod }));
    b.step("baseline-scaling", "Measure task switching, trace formatting, and long-tape reduction").dependOn(&scaling.step);

    const run_examples_exe = b.addExecutable(.{
        .name = "marionette-run",
        .root_module = run_examples_mod,
    });
    b.installArtifact(run_examples_exe);

    const run_examples_cmd = b.addRunArtifact(run_examples_exe);
    run_examples_cmd.addPassthruArgs();

    const run_examples_step = b.step("run-example", "Run a Marionette example by seed");
    run_examples_step.dependOn(&run_examples_cmd.step);

    const release_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/release_symbol_probe.zig"),
        .target = target,
        .optimize = .fast,
        .strip = true,
    });
    release_probe_mod.addImport("marionette", release_mod);

    const release_probe_exe = b.addExecutable(.{
        .name = "marionette-release-symbol-probe",
        .root_module = release_probe_mod,
    });

    const check_release_symbols_cmd = b.addSystemCommand(&.{
        "sh",
        "tests/check_release_symbols.sh",
    });
    check_release_symbols_cmd.addArtifactArg(release_probe_exe);

    const check_release_symbols_step = b.step(
        "check-release-symbols",
        "Verify production release binary does not contain simulation-only symbols",
    );
    check_release_symbols_step.dependOn(&check_release_symbols_cmd.step);

    // SVE makes LLVM reserve registers that the fiber switch could otherwise
    // name as clobbers, and the warning only appears during code generation.
    // Request the binary so the compile step cannot skip LLVM.
    const sve_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .linux,
            .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.neoverse_v1 },
        }),
        .optimize = .safe,
    }) });
    _ = sve_tests.getEmittedBin();
    b.step("check-sve", "Compile the simulator for an SVE AArch64 Linux target").dependOn(&sve_tests.step);

    if (b.lazyDependency("xitdb", .{
        .target = target,
        .optimize = optimize,
    })) |xitdb_dep| {
        const validate_xitdb_mod = b.createModule(.{
            .root_source_file = b.path("validation/xitdb_durability.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_xitdb_mod.addImport("marionette", mod);
        validate_xitdb_mod.addImport("xitdb", xitdb_dep.module("xitdb"));

        _ = addValidation(b, validate_xitdb_mod, "validate-xitdb", "Run xitdb under Marionette");
    }

    if (b.lazyDependency("mailbox", .{
        .target = target,
        .optimize = optimize,
    })) |mailbox_dep| {
        const validate_mailbox_mod = b.createModule(.{
            .root_source_file = b.path("validation/mailbox_concurrency.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_mailbox_mod.addImport("marionette", mod);
        validate_mailbox_mod.addImport("mailbox", mailbox_dep.module("mailbox"));

        _ = addValidation(b, validate_mailbox_mod, "validate-mailbox", "Run Mailbox under Marionette");
    }

    // Ochi's pinned build and transitive dependencies still require Zig 0.16.
    // Keep an explicit failure instead of silently reporting validation success.
    const ochi_unavailable = b.addFail("validate-ochi is unavailable on Zig 0.17: the pinned Ochi dependencies require Zig 0.16");
    b.step("validate-ochi", "Unavailable until Ochi supports Zig 0.17").dependOn(&ochi_unavailable.step);

    if (b.lazyDependency("dusty", .{
        .target = target,
        .optimize = optimize,
        .use_tls = false,
    })) |dusty_dep| {
        const validate_dusty_mod = b.createModule(.{
            .root_source_file = b.path("validation/dusty_http.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_dusty_mod.addImport("marionette", mod);
        validate_dusty_mod.addImport("dusty", dusty_dep.module("dusty"));

        _ = addValidation(
            b,
            validate_dusty_mod,
            "validate-dusty",
            "Run the unmodified dusty HTTP client/server under Marionette",
        );
    }

    if (b.lazyDependency("beanstalkz", .{
        .target = target,
        .optimize = optimize,
    })) |beanstalkz_dep| {
        const validate_beanstalkz_mod = b.createModule(.{
            .root_source_file = b.path("validation/beanstalkz_queue.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_beanstalkz_mod.addImport("marionette", mod);
        validate_beanstalkz_mod.addImport("beanstalkz", beanstalkz_dep.module("beanstalkz"));

        _ = addValidation(
            b,
            validate_beanstalkz_mod,
            "validate-beanstalkz",
            "Run the unmodified beanstalkz queue client under Marionette",
        );
    }

    if (b.lazyDependency("redis", .{
        .target = target,
        .optimize = optimize,
    })) |redis_dep| {
        const validate_redis_mod = b.createModule(.{
            .root_source_file = b.path("validation/redis_client.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_redis_mod.addImport("marionette", mod);
        validate_redis_mod.addImport("redis", redis_dep.module("redis"));
        _ = addValidation(b, validate_redis_mod, "validate-redis", "Run the unmodified Redis client under Marionette");
    }

    // Campaign-to-regression validation on pinned storage and network SUTs.
    // Each workload runs as three processes: a campaign that kills itself
    // partway, a fresh process that resumes it, and a fresh process that
    // replays and reduces every retained failure from its capsule.
    const campaign_cases = b.option(u64, "campaign-cases", "Cases per external campaign workload") orelse 48;
    const campaign_dir = b.option([]const u8, "campaign-dir", "Directory for external campaign evidence, relative to the build root") orelse "zig-out/campaigns";
    if (b.lazyDependency("xitdb", .{ .target = target, .optimize = optimize })) |xitdb_dep| {
        if (b.lazyDependency("redis", .{ .target = target, .optimize = optimize })) |redis_dep| {
            const campaign_mod = b.createModule(.{
                .root_source_file = b.path("validation/campaign/main.zig"),
                .target = target,
                .optimize = optimize,
            });
            campaign_mod.addImport("marionette", mod);
            campaign_mod.addImport("xitdb", xitdb_dep.module("xitdb"));
            campaign_mod.addImport("redis", redis_dep.module("redis"));
            const campaign_exe = b.addExecutable(.{ .name = "marionette-campaigns", .root_module = campaign_mod });

            const validate_campaigns = b.step("validate-campaigns", "Run, kill, resume, replay, and reduce campaigns on pinned xitdb and redis.zig");
            const cases = b.fmt("{d}", .{campaign_cases});
            const kill_after = b.fmt("{d}", .{@max(campaign_cases / 3, 1)});
            const workloads = [_][]const u8{
                "xitdb-acknowledged-history",
                "xitdb-victim-durable-mutant",
                "redis-at-least-once",
                "redis-exactly-once-mutant",
            };
            for (workloads) |workload| {
                const killed = b.addRunArtifact(campaign_exe);
                killed.addArgs(&.{ campaign_dir, workload, "run", "--cases", cases, "--kill-after-cases", kill_after });
                killed.expectExitCode(75);
                const resumed = b.addRunArtifact(campaign_exe);
                resumed.addArgs(&.{ campaign_dir, workload, "resume", "--cases", cases });
                resumed.step.dependOn(&killed.step);
                const verified = b.addRunArtifact(campaign_exe);
                verified.addArgs(&.{ campaign_dir, workload, "verify" });
                verified.step.dependOn(&resumed.step);
                for ([_]*std.Build.Step.Run{ killed, resumed, verified }) |run| {
                    run.setCwd(b.path("."));
                    run.has_side_effects = true;
                }
                validate_campaigns.dependOn(&verified.step);
            }
        }
    }

    if (b.lazyDependency("pg", .{
        .target = target,
        .optimize = optimize,
        .openssl = false,
    })) |pg_dep| {
        const validate_pg_mod = b.createModule(.{
            .root_source_file = b.path("validation/pg_client.zig"),
            .target = target,
            .optimize = optimize,
        });
        validate_pg_mod.addImport("marionette", mod);
        validate_pg_mod.addImport("pg", pg_dep.module("pg"));
        _ = addValidation(b, validate_pg_mod, "validate-pg", "Run the unmodified pg.zig client under Marionette");
    }

    const validate_bounded_queue_mod = b.createModule(.{
        .root_source_file = b.path("validation/bounded_queue_concurrency.zig"),
        .target = target,
        .optimize = optimize,
    });
    validate_bounded_queue_mod.addImport("marionette", mod);

    const run_validate_bounded_queue = addValidation(
        b,
        validate_bounded_queue_mod,
        "validate-bounded-queue",
        "Run the cooperative bounded-queue capability validation",
    );

    const validate_std_io_net_kv_mod = b.createModule(.{
        .root_source_file = b.path("validation/std_io_net_kv.zig"),
        .target = target,
        .optimize = optimize,
    });
    validate_std_io_net_kv_mod.addImport("marionette", mod);
    validate_std_io_net_kv_mod.addImport("examples", examples_mod);
    run_examples_mod.addImport("std_io_net_kv_validation", validate_std_io_net_kv_mod);

    const run_validate_std_io_net_kv = addValidation(
        b,
        validate_std_io_net_kv_mod,
        "validate-std-io-net-kv",
        "Run the std.Io.net KV capability validation",
    );

    const validate_kv_compat_mod = b.createModule(.{
        .root_source_file = b.path("validation/kv_compat.zig"),
        .target = target,
        .optimize = optimize,
    });
    validate_kv_compat_mod.addImport("marionette", mod);
    validate_kv_compat_mod.addImport("examples", examples_mod);

    const run_validate_kv_compat = addValidation(
        b,
        validate_kv_compat_mod,
        "validate-kv-compat",
        "Run the KV compatibility lifecycle (WAL, compaction rename, recovery) under Marionette",
    );

    const seed_sweep_count = b.option(
        usize,
        "seed-sweep-count",
        "Number of deterministic seeds to run per nightly scenario",
    ) orelse 1_000;
    const seed_sweep_shards = b.option(u32, "seed-sweep-shards", "Parallel processes over disjoint seed indices (default 1)") orelse 1;
    if (seed_sweep_shards == 0) @panic("seed-sweep-shards must be positive");
    const seed_sweep_options = b.addOptions();
    seed_sweep_options.addOption(usize, "count", seed_sweep_count);
    seed_sweep_options.addOption(u64, "shards", seed_sweep_shards);

    const seed_sweep_mod = b.createModule(.{
        .root_source_file = b.path("validation/nightly_seed_sweep.zig"),
        .target = target,
        .optimize = optimize,
    });
    seed_sweep_mod.addImport("marionette", mod);
    seed_sweep_mod.addImport("examples", examples_mod);
    seed_sweep_mod.addOptions("seed_sweep_options", seed_sweep_options);

    const seed_sweep_test = b.addTest(.{ .root_module = seed_sweep_mod });
    const seed_sweep_step = b.step("seed-sweep", "Run the deterministic seed sweep in isolated shards");
    for (0..seed_sweep_shards) |index| {
        const shard_run = b.addRunArtifact(seed_sweep_test);
        shard_run.setEnvironmentVariable("MARIONETTE_SWEEP_SHARD_INDEX", b.fmt("{d}", .{index}));
        seed_sweep_step.dependOn(&shard_run.step);
    }

    const tests_mod = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    tests_mod.addImport("marionette", mod);
    tests_mod.addImport("examples", examples_mod);
    tests_mod.addOptions("marionette_repro", reproOptions(b));

    const tests = b.addTest(.{ .root_module = tests_mod });
    const run_tests = b.addRunArtifact(tests);

    const tidy = build_support.addTidyStep(b, b.path("src/main_tidy.zig"), .{
        .paths = &.{ "src", "examples", "tests", "validation" },
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_example_tests.step);
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&discovery_tests.step);
    test_step.dependOn(&run_validate_bounded_queue.step);
    test_step.dependOn(&run_validate_std_io_net_kv.step);
    test_step.dependOn(&run_validate_kv_compat.step);
    test_step.dependOn(&tidy.step);

    const run_tidy_consumer_test = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "test",
        "--build-file",
    });
    run_tidy_consumer_test.addFileArg2(b.path("tests/tidy_consumer/build.zig"), .{});
    test_step.dependOn(&run_tidy_consumer_test.step);

    // The fiber overflow diagnostics are POSIX-only and their subprocess
    // test must execute the crash binary it builds, so wire it only when
    // building natively for a guard-page target.
    const guard_page_target = switch (target.result.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
        else => false,
    };
    if (guard_page_target and target.query.isNative()) {
        const overflow_crash_mod = b.createModule(.{
            .root_source_file = b.path("tests/fiber_overflow_crash.zig"),
            .target = target,
            .optimize = optimize,
        });
        overflow_crash_mod.addImport("marionette", mod);
        const overflow_crash_exe = b.addExecutable(.{
            .name = "marionette-fiber-overflow-crash",
            .root_module = overflow_crash_mod,
        });

        const overflow_check_mod = b.createModule(.{
            .root_source_file = b.path("tests/fiber_overflow_check.zig"),
            .target = target,
            .optimize = optimize,
        });
        const overflow_check_exe = b.addExecutable(.{
            .name = "marionette-fiber-overflow-check",
            .root_module = overflow_check_mod,
        });

        const run_overflow_check = b.addRunArtifact(overflow_check_exe);
        run_overflow_check.addArtifactArg(overflow_crash_exe);
        run_overflow_check.addArg("overflow");
        test_step.dependOn(&run_overflow_check.step);

        const run_non_fiber_check = b.addRunArtifact(overflow_check_exe);
        run_non_fiber_check.addArtifactArg(overflow_crash_exe);
        run_non_fiber_check.addArg("non-fiber-fault");
        test_step.dependOn(&run_non_fiber_check.step);
    }
}
