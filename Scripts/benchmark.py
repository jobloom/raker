#!/usr/bin/env python3
"""Measure metadata scans on disposable trees; never purge the machine's file cache."""
import argparse
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--files", type=int, nargs="+", default=[10_000])
parser.add_argument("--runs", type=int, default=3)
parser.add_argument("--enforce", action="store_true", help="Fail if warm-scan roadmap budgets are exceeded.")
parser.add_argument("--output", type=Path)
args = parser.parse_args()
if not all(0 < n <= 1_000_000 for n in args.files) or not 1 <= args.runs <= 10:
    parser.error("Use 1–1,000,000 files and 1–10 measured runs.")
root = Path(__file__).resolve().parent.parent
wrapper = str(root / "Scripts/swift-package.sh")
subprocess.run([wrapper, "build", "-c", "release", "--product", "raker"], check=True, stdout=sys.stderr)
binary_dir = subprocess.check_output([wrapper, "build", "-c", "release", "--show-bin-path"], text=True).strip()
binary = str(Path(binary_dir) / "raker")
results = []
for file_count in args.files:
    print(f"Creating {file_count:,} empty files (metadata-only fixture)…", file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory(prefix="raker-benchmark-") as temp:
        base = Path(temp)
        folders = (file_count + 999) // 1000
        for number in range(folders):
            folder = base / f"folder-{number:04d}"
            folder.mkdir()
            for item in range(min(1000, file_count - number * 1000)):
                fd = os.open(folder / f"file-{item:04d}.bin", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                os.close(fd)
        samples = []
        storage = []
        for run in range(args.runs + 1):
            report = json.loads(subprocess.check_output([binary, "du", temp, "--depth", "0", "--json"], text=True))
            if not report["completed"] or report["skipped"] or report["root"]["items"] != file_count + folders:
                raise RuntimeError("Incomplete fixture scan or incorrect item count")
            print(f"  Pass {run + 1}: {report['durationSeconds']:.3f} s", file=sys.stderr, flush=True)
            samples.append(report["durationSeconds"])
            storage.append(report["treeStorageBytes"])
        median = statistics.median(samples[1:])
        time_budget = {10_000: 1.0, 1_000_000: 10.0}.get(file_count)
        memory_budget = 150_000_000 if file_count == 1_000_000 else None
        passed = (time_budget is None or median < time_budget) and (memory_budget is None or max(storage) < memory_budget)
        results.append(dict(files=file_count, entries=file_count + folders + 1,
                            firstPassSeconds=samples[0], warmMedianSeconds=median,
                            warmPassSeconds=samples[1:], treeStorageBytes=max(storage),
                            warmTimeBudgetSeconds=time_budget, treeStorageBudgetBytes=memory_budget,
                            budgetPassed=passed))
        print("  Removing disposable fixture…", file=sys.stderr, flush=True)
output = dict(system=platform.platform(), architecture=platform.machine(),
              cacheNote="First pass cache state is uncontrolled; subsequent passes are warm. Cold scans are not measured.",
              memoryNote="Tree column capacities only; excludes allocator overhead, diagnostic strings and other process memory.",
              results=results)
encoded = json.dumps(output, indent=2) + "\n"
if args.output:
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(encoded)
print(encoded, end="")
if args.enforce and not all(r["budgetPassed"] for r in results):
    sys.exit(1)
