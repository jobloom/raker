#!/usr/bin/env python3
"""Measure metadata scans on disposable trees; never purge the machine's file cache.

The memory budget is checked against the size tree's own estimate of its columns
(treeStorageBytes). The scanning process's peak resident memory is reported too, but not
checked: it also holds the walker's buffers, the runtime and the JSON output.
"""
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
package = root / "Packages/RakerKit"
# The SDK and flags make app builds with (Scripts/common.sh), so the two share one release build.
sdk, *swift_flags = subprocess.check_output(
    ["bash", "-c", '. "$0" && printf "%s\\0" "$SDKROOT" "${swift_flags[@]}"', str(root / "Scripts/common.sh")],
    text=True).split("\0")[:-1]
build_env = dict(os.environ, SDKROOT=sdk)
subprocess.run(["swift", "build", "-c", "release", "--product", "raker", *swift_flags], cwd=package, env=build_env,
               check=True, stdout=sys.stderr)
binary_dir = subprocess.check_output(["swift", "build", "-c", "release", "--show-bin-path", *swift_flags], cwd=package,
                                     env=build_env, text=True).strip()
binary = str(Path(binary_dir) / "raker")


def scan(path):
    """Runs `raker du` on `path`; returns its JSON report and its peak resident bytes."""
    process = subprocess.Popen([binary, "du", path, "--depth", "0", "--json"], stdout=subprocess.PIPE, text=True)
    output = process.stdout.read()
    process.stdout.close()
    _, status, usage = os.wait4(process.pid, 0)
    process.returncode = os.waitstatus_to_exitcode(status)
    if process.returncode != 0:
        raise RuntimeError(f"raker du exited with {process.returncode}")
    return json.loads(output), usage.ru_maxrss  # bytes on macOS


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
        resident = []
        for run in range(args.runs + 1):
            report, peak = scan(temp)
            if not report["completed"] or report["skipped"] or report["root"]["items"] != file_count + folders:
                raise RuntimeError("Incomplete fixture scan or incorrect item count")
            print(f"  Pass {run + 1}: {report['durationSeconds']:.3f} s", file=sys.stderr, flush=True)
            samples.append(report["durationSeconds"])
            storage.append(report["treeStorageBytes"])
            resident.append(peak)
        median = statistics.median(samples[1:])
        time_budget = {10_000: 1.0, 1_000_000: 10.0}.get(file_count)
        memory_budget = 150_000_000 if file_count == 1_000_000 else None
        passed = (time_budget is None or median < time_budget) and (memory_budget is None or max(storage) < memory_budget)
        results.append(dict(files=file_count, entries=file_count + folders + 1,
                            firstPassSeconds=samples[0], warmMedianSeconds=median,
                            warmPassSeconds=samples[1:], treeStorageBytes=max(storage),
                            peakResidentBytes=max(resident),
                            warmTimeBudgetSeconds=time_budget, treeStorageBudgetBytes=memory_budget,
                            budgetPassed=passed))
        print("  Removing disposable fixture…", file=sys.stderr, flush=True)
output = dict(system=platform.platform(), architecture=platform.machine(),
              cacheNote="First pass cache state is uncontrolled; subsequent passes are warm. Cold scans are not measured.",
              memoryNote="The budget applies to treeStorageBytes, the tree's column capacities. peakResidentBytes is the "
                         "whole scanning process and isn't checked.",
              results=results)
encoded = json.dumps(output, indent=2) + "\n"
if args.output:
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(encoded)
print(encoded, end="")
if args.enforce and not all(r["budgetPassed"] for r in results):
    sys.exit(1)
