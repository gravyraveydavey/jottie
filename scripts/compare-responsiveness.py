#!/usr/bin/env python3
"""Compare the same Jottie workloads using release-test logs or recorded samples."""
import argparse
import json
import math
import re
import statistics
from pathlib import Path


def add_samples(result, name, values, source):
    if not values or any(not math.isfinite(v) or v <= 0 for v in values):
        raise ValueError(f"Invalid milliseconds for {name} in {source}")
    result.setdefault(name, []).extend(values)


def samples(paths):
    result = {}
    for path in paths:
        for line in path.read_text().splitlines():
            if line.startswith("JOTTIE_BENCH "):
                _, name, raw = line.split(" ", 2)
                values = json.loads(raw)
            elif match := re.fullmatch(r"Jottie synthetic scale: (\d+) meetings / \d+ passages; "
                                       r"warm metadata \+ FTS page: ([\d.eE+\-]+) seconds", line):
                name = "catalog_scale_" + match[1]
                values = [1000 * float(match[2])]
            else:
                continue
            add_samples(result, name, values, path)
    return result


def recorded_samples(path):
    recording = json.loads(path.read_text())
    revisions = {"base": {}, "branch": {}}
    for group in ("runs", "repeatCatalog", "speech"):
        for run, measurements in recording[group].items():
            revision = run.split("-", 1)[0]
            for name, values in measurements.items():
                add_samples(revisions[revision], name, values, path)
    return revisions["base"], revisions["branch"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", nargs="+", type=Path, help="Baseline Swift test logs")
    parser.add_argument("--branch", nargs="+", type=Path, help="Branch Swift test logs")
    parser.add_argument("--samples", type=Path, help="Saved Jottie benchmark samples JSON")
    args = parser.parse_args()
    if args.samples and not (args.baseline or args.branch):
        baseline, branch = recorded_samples(args.samples)
    elif args.baseline and args.branch and not args.samples:
        baseline, branch = samples(args.baseline), samples(args.branch)
    else:
        parser.error("Supply --samples, or both --baseline and --branch.")
    if not baseline or baseline.keys() != branch.keys():
        parser.error("Both revisions must report the same nonempty set of workloads.")
    print("| Workload | Samples per revision | Base median (ms) | Branch median (ms) | "
          "Change | Base p95 (ms) | Branch p95 (ms) |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name, before in baseline.items():
        after = branch[name]
        n = len(before)
        if n != len(after):
            parser.error(f"Different sample counts for {name}")
        a, b = statistics.median(before), statistics.median(after)
        change = 100 * (b / a - 1)
        precision = 3 if change < -99.95 else 1
        i = math.ceil(.95 * n) - 1
        print(f"| {name} | {n} | {a:.4f} | {b:.4f} | {change:+.{precision}f}% | "
              f"{sorted(before)[i]:.4f} | {sorted(after)[i]:.4f} |")


if __name__ == "__main__":
    main()
