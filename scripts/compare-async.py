#!/usr/bin/env python3
"""Compare optimized read-only cores after matched hidden polling, never the app.

First run: bash scripts/check.sh && bash scripts/check-async.sh
Requires macOS vmmap and a supported, cool Apple Silicon Air. About 140 seconds.
"""
import json
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tests"))
from CoreIntegrationTests import request, wait_request, ENABLE, HIDDEN, STATUS, STOP


def main():
    output = ROOT / ".build/async-comparison"
    output.mkdir(parents=True, exist_ok=True)
    results = []
    for run in range(1, 4):
        with tempfile.TemporaryDirectory(prefix="ff-async.", dir="/tmp") as directory:
            processes = []
            try:
                names = ["read-only-core", "async-read-only-core"]
                if run == 2:
                    names.reverse()
                for name in names:
                    path = str(Path(directory) / (name + ".sock"))
                    process = subprocess.Popen([str(ROOT / ".build/checks" / name), path])
                    processes.append((name, path, process))
                    state = wait_request(path, ENABLE)
                    assert state[4] and state[6] and not state[10], "Fixture needs valid sensors/profiles and normal power mode"
                    request(path, HIDDEN)
                time.sleep(45)
                for name, path, process in processes:
                    state = request(path, STATUS)
                    assert state[4] and not state[5] and not state[10], "Power transition invalidated cool, normal-power comparison"
                    capture = subprocess.check_output(["vmmap", "-summary", str(process.pid)], text=True)
                    (output / f"{run}-{name}.txt").write_text(capture)
                    match = re.search(r"Physical footprint:\s+([\d.]+)([KMG])", capture)
                    assert match, "vmmap did not report physical footprint"
                    kib = float(match[1]) * {"K": 1, "M": 1024, "G": 1024**2}[match[2]]
                    results.append({"run": run, "core": name, "footprint_KiB": kib})
                    print(results[-1], flush=True)
            finally:
                for _, path, process in processes:
                    if process.poll() is None:
                        try:
                            request(path, STOP)
                        except OSError:
                            process.terminate()
                        process.wait(timeout=10)
    (output / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    for name in ["read-only-core", "async-read-only-core"]:
        print(name, "median KiB:", statistics.median(r["footprint_KiB"] for r in results if r["core"] == name))


if __name__ == "__main__":
    main()
