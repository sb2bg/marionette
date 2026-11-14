#!/usr/bin/env python3
"""Compare prebuilt Marionette benchmark executables in alternating order.

Compilation is deliberately separate. Both executables must use the same
benchmark source, Zig version, target, optimization, and allocator. Deterministic
JSON fields must match in every run; only elapsed_ns may change.
"""
import argparse
import json
import platform
import statistics
import subprocess
from pathlib import Path


def run(executable):
    result = subprocess.run([str(executable)], check=True, capture_output=True, text=True)
    return json.loads(result.stdout)


def stable(value):
    if isinstance(value, dict):
        return {k: stable(v) for k, v in value.items() if k != "elapsed_ns"}
    if isinstance(value, list):
        return [stable(v) for v in value]
    return value


def timings(value, path=""):
    for key, item in value.items():
        name = f"{path}.{key}" if path else key
        if key == "elapsed_ns":
            yield path, item
        elif isinstance(item, dict):
            yield from timings(item, name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", type=Path, required=True)
    parser.add_argument("--after", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.runs < 3:
        parser.error("use at least three measured runs")
    executables = {"before": args.before.resolve(), "after": args.after.resolve()}
    reference = stable(run(executables["before"]))
    if stable(run(executables["after"])) != reference:
        raise SystemExit("before/after deterministic output mismatch during warmup")
    records = {"before": [], "after": []}
    for iteration in range(args.runs):
        order = ("before", "after") if iteration % 2 == 0 else ("after", "before")
        for label in order:
            measured = run(executables[label])
            if stable(measured) != reference:
                raise SystemExit(f"deterministic output mismatch: {label}, round {iteration}")
            records[label].append(measured)
        print(f"completed pair {iteration + 1}/{args.runs}", flush=True)
    comparisons = {}
    for name, _ in timings(records["before"][0]):
        values = {label: [dict(timings(record))[name] for record in runs] for label, runs in records.items()}
        medians = {label: statistics.median(ns) for label, ns in values.items()}
        comparisons[name] = {
            "before_median_ns": medians["before"],
            "after_median_ns": medians["after"],
            "speedup": medians["before"] / medians["after"],
            "time_saved_percent": 100 * (1 - medians["after"] / medians["before"]),
            "ranges_ns": {label: [min(ns), max(ns)] for label, ns in values.items()},
        }
    output = {
        "host": platform.platform(),
        "runs": args.runs,
        "method": "one warmup per executable, then alternating paired runs; medians; compilation excluded",
        "deterministic_outputs_equal": True,
        "comparison": comparisons,
        "raw": records,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(output, indent=2) + "\n")
    print(json.dumps(comparisons, indent=2))


if __name__ == "__main__":
    main()
