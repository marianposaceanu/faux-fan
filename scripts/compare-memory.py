#!/usr/bin/env python3
"""Build and measure paired read-only C/Swift fixtures, not the production core.

Requires a supported MacBook Air and Xcode. Takes about three minutes.
No settings writes, preference persistence, IPC, or production process control.
"""
import os
from pathlib import Path
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".build" / "memory-comparison"


def run(*args):
    return subprocess.run(args, cwd=ROOT, check=True, text=True, capture_output=True).stdout


def main():
    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    OUT.mkdir(parents=True, exist_ok=True)
    # Keep the original experiment reproducible without retaining a second
    # production implementation. A full Git clone contains this pre-rewrite revision.
    baseline = OUT / "c-baseline"
    baseline.mkdir(exist_ok=True)
    revision = "f67a062b5055fa2dc74f5c7eaa0a88a87c58ee75"
    for filename in ("SMC.c", "SMC.h", "CoreSupport.c", "CoreSupport.h"):
        (baseline / filename).write_text(run("git", "show", f"{revision}:FauxFan/{filename}"))
    objects = []
    for source in ("SMC", "CoreSupport"):
        obj = str(OUT / f"{source}.o")
        run("xcrun", "clang", "-Os", "-arch", "arm64", "-mmacosx-version-min=13.0",
            "-c", str(baseline / f"{source}.c"), "-o", obj)
        objects.append(obj)
    frameworks = ["-framework", "CoreFoundation", "-framework", "IOKit"]
    run("xcrun", "clang", "-Os", "-arch", "arm64", "-mmacosx-version-min=13.0",
        "-I", str(baseline), "Tests/MemoryBaseline.c", *objects, *frameworks, "-o", str(OUT / "c"))
    run("xcrun", "swiftc", "-Osize", "-whole-module-optimization", "-target", "arm64-apple-macosx13.0",
        "-import-objc-header", str(baseline / "CoreSupport.h"), "Tests/MemoryBaseline.swift",
        *objects, *frameworks, "-o", str(OUT / "swift"))
    metadata = run("sw_vers") + run("uname", "-m") + run("sysctl", "-n", "hw.model")
    metadata += run("xcrun", "swiftc", "--version") + run("xcrun", "clang", "--version")
    for language in ("c", "swift"):
        metadata += f"\n{language} executable: {(OUT / language).stat().st_size} bytes\n"
        metadata += run("otool", "-L", str(OUT / language))
    (OUT / "environment.txt").write_text(metadata)
    print(metadata, flush=True)
    for trial in range(1, 4):
        # Alternate launch order to reduce systematic first-process bias.
        order = ("c", "swift") if trial % 2 else ("swift", "c")
        started = time.monotonic()
        processes = {name: subprocess.Popen([str(OUT / name)], stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE, text=True) for name in order}
        # Both fixtures sleep until t=5, then read at t≈5,15,25,35,45 and exit at t≈55.
        for phase, deadline in (("idle", 2), ("sampled", 49)):
            time.sleep(max(0, started + deadline - time.monotonic()))
            for name, process in processes.items():
                report = run("vmmap", "-summary", str(process.pid))
                (OUT / f"{trial}-{name}-{phase}.txt").write_text(report)
                footprint = [line.strip() for line in report.splitlines() if "Physical footprint" in line]
                print(f"trial={trial} {name} {phase}: {'; '.join(footprint)}", flush=True)
        for name, process in processes.items():
            stdout, stderr = process.communicate(timeout=30)
            (OUT / f"{trial}-{name}-workload.txt").write_text(stdout + stderr)
            print(f"trial={trial} {name}: {stdout.strip()}", flush=True)
            if process.returncode:
                raise RuntimeError(f"{name} workload failed: {stdout}{stderr}")
    print(f"Raw reports: {OUT}")


if __name__ == "__main__":
    main()
