#!/usr/bin/env python3
"""Measure precompiled nightly sweep tests, including process startup.

Build before/after with identical count and safe optimization. Build the
parallel executable with options.shards matching --shards. Each process runs
all three scenarios over its partition of the same global seed indices.
"""
import argparse
import json
import os
import platform
import statistics
import subprocess
import time
from pathlib import Path


def measure(executable, shards):
    started = time.perf_counter_ns()
    children = []
    try:
        for index in range(shards):
            env = dict(os.environ, MARIONETTE_SWEEP_SHARD_INDEX=str(index))
            children.append(subprocess.Popen([str(executable.resolve())], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE))
        for child in children:
            _, stderr = child.communicate()
            if child.returncode:
                raise RuntimeError(stderr.decode(errors="replace"))
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
            child.wait()
    return time.perf_counter_ns() - started


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--before", type=Path, required=True)
    p.add_argument("--after", type=Path, required=True)
    p.add_argument("--parallel", type=Path, required=True)
    p.add_argument("--shards", type=int, default=4)
    p.add_argument("--cases-per-scenario", type=int, required=True)
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--output", type=Path, required=True)
    a = p.parse_args()
    if a.shards < 1 or a.runs < 3 or a.cases_per_scenario < 1:
        p.error("positive counts and at least three runs are required")
    commands = {"before": (a.before, 1), "after": (a.after, 1), "parallel": (a.parallel, a.shards)}
    for command in commands.values():
        measure(*command)
    raw = {name: [] for name in commands}
    for iteration in range(a.runs):
        order = list(commands) if iteration % 2 == 0 else list(reversed(commands))
        for name in order:
            raw[name].append(measure(*commands[name]))
        print(f"completed sweep round {iteration + 1}/{a.runs}", flush=True)
    medians = {name: statistics.median(values) for name, values in raw.items()}
    result = {
        "host": platform.platform(), "runs": a.runs, "cases_per_scenario": a.cases_per_scenario,
        "scenarios": 3, "shards": a.shards, "optimize": "safe", "allocator": "std.testing.allocator",
        "method": "one warmup per configuration, alternating run order; wall time includes startup; compilation excluded",
        "median_ns": medians, "raw_ns": raw,
        "serial_speedup": medians["before"] / medians["after"],
        "parallel_speedup_over_before": medians["before"] / medians["parallel"],
        "parallel_speedup_over_after": medians["after"] / medians["parallel"],
    }
    a.output.parent.mkdir(parents=True, exist_ok=True)
    a.output.write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
