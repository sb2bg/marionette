#!/usr/bin/env python3
"""Check pinned downstream scenarios against the current Marionette source."""
import argparse
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ZIG = os.environ.get("ZIG", "zig")
PINS = {
    "jig": "9db3f53923e9384c7d75160f158f37490df0f1c3",
    "raftz": "8273007b4247e7c5ef17f8f954042fa79277360c",
}


def export(repo, project, dest):
    # Ignore working-tree changes and avoid copying build caches or modifying
    # either checkout. Only the downstream repository needs to have the pin.
    paths = ["src"] if project == "jig" else [
        "build.zig", "build.zig.zon", "src", "tests", "vendor/nanozlog",
        "vendor/marionette/build.zig", "vendor/marionette/build.zig.zon",
    ]
    archive = subprocess.check_output(
        ["git", "-C", repo, "archive", PINS[project], "--", *paths]
    )
    subprocess.run(["tar", "-xf", "-"], input=archive, cwd=dest, check=True)


def jig(dest):
    (dest / "check.zig").write_text(
        'test {\n'
        '    _ = @import("src/testing/Sim.zig");\n'
        '    _ = @import("src/session/crash_test.zig");\n'
        '}\n'
    )
    (dest / "options.zig").write_text(
        "pub const sim_seed: u64 = 0;\n"
        "pub const sim_seeds: u64 = 16;\n"
        "pub const trace = false;\n"
    )
    subprocess.run([
        ZIG, "test", "-Osafe", "--dep", "marionette", "--dep", "test_options",
        "--dep", "build_options=test_options", "-Mroot=check.zig",
        "-Osafe", f"-Mmarionette={ROOT / 'src/root.zig'}", "-Mtest_options=options.zig",
        "--test-filter", "src.testing.Sim", "--test-filter", "src.session.crash_test",
    ], cwd=dest, check=True)


def raftz(dest, linux_arm64):
    shutil.copytree(ROOT / "src", dest / "vendor/marionette/src")
    cmd = [ZIG, "build", "wal-durability", "-Doptimize=safe"]
    if linux_arm64:
        # The upstream build configures a Linux-only dependency. Export the
        # same test binary for a Linux runner without modifying the test root.
        build = dest / "build.zig"
        text = build.read_text()
        marker = "const run_wal_durability = b.addRunArtifact(wal_durability_tests);"
        if text.count(marker) != 1:
            raise RuntimeError("unexpected raftz WAL build step")
        build.write_text(text.replace(marker, (
            'const install_wal = b.addInstallArtifact(wal_durability_tests, .{});\n'
            '        b.step("install-wal-test", "Install WAL test").dependOn(&install_wal.step);\n'
            '        ' + marker
        )))
        cmd[2] = "install-wal-test"
        cmd.append("-Dtarget=aarch64-linux-musl")
    subprocess.run(cmd, cwd=dest, check=True)
    if linux_arm64:
        binary = dest / "zig-out/bin/wal-durability"
        with binary.open("rb") as src, linux_arm64.open("xb") as dst:
            shutil.copyfileobj(src, dst)
        linux_arm64.chmod(0o755)
        print(f"Built {linux_arm64}. Run it on ARM64 Linux to check the WAL tests.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", choices=PINS)
    parser.add_argument("checkout", type=Path)
    parser.add_argument("--emit-linux-arm64", type=Path, metavar="FILE",
                        help="only build the raftz WAL tests for an ARM64 Linux runner")
    args = parser.parse_args()
    if args.emit_linux_arm64 and args.project != "raftz":
        parser.error("--emit-linux-arm64 applies only to raftz")
    with tempfile.TemporaryDirectory(prefix="marionette-") as tmp:
        dest = Path(tmp)
        export(args.checkout, args.project, dest)
        if args.project == "jig":
            jig(dest)
        else:
            raftz(dest, args.emit_linux_arm64)


if __name__ == "__main__":
    main()
