#!/usr/bin/env python3
"""Compare the read-only core fixture of two revisions for CPU time and memory.

    python3 scripts/measure-core.py --baseline HEAD

Builds a trusted local Git revision and the current worktree with identical
compiler settings, then alternates paired trials between them on this machine.
Only the CORE_READ_ONLY fixture runs: no power writes, no real settings file,
no contact with an installed app. Requires a supported, cool, mains-stable Apple
Silicon Mac, macOS `vmmap`, and Xcode. The default run takes about 20 minutes.

The baseline revision's sources are compiled and executed. Pass a ref you trust
in your own clone — never a ref fetched from an untrusted remote.
"""
import argparse
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]

# The read-only fixture is exactly the core plus its shared helpers, matching the
# `read-only-core` build in scripts/check.sh. Every Core/*.swift file of a
# revision is included, so a revision that adds one needs no change here.
SHARED_SOURCES = ("FauxFan/SystemAccess.swift", "FauxFan/CoreIPC.swift", "FauxFan/ThermalPolicy.swift")
CORE_DIRECTORY = "Core"

# Identical for both sides, and the same settings the shipped core is built with
# (scripts/build-core.sh). A difference here would measure the compiler, not the core.
SWIFT_FLAGS = (
    "-swift-version", "6", "-strict-concurrency=complete",
    "-Osize", "-whole-module-optimization",
    "-target", "arm64-apple-macosx13.0",
    "-D", "CORE_READ_ONLY",
)

# Both protocol 1 and protocol 2 snapshots keep the original flag byte offsets,
# so one reader covers both revisions.
FLAG_NAMES = ("enabled", "owns", "supported", "profiles_valid", "battery", "charger", "active", "stopped")

CPU_RESOLUTION_CAVEAT = (
    "CPU is a delta of the kernel's cumulative per-process time as reported by `ps -o time`, "
    "which is accumulated in coarse scheduler ticks and printed to hundredths of a second. "
    "Over a window this short an idle core's true cost is near the accounting floor, so treat "
    "small CPU differences as indistinguishable and compare orders of magnitude, not percentages."
)
MEMORY_NOTE = (
    "Memory is `vmmap -summary` physical footprint, the same figure Activity Monitor shows, "
    "not resident set size: it counts compressed and swapped pages the process is still charged for."
)


# --- Parsing and reporting: pure, hardware-free, covered by Tests/BenchmarkTests.py ---

def parse_footprint_kib(report):
    """KiB of physical footprint from a `vmmap -summary` report."""
    match = re.search(r"Physical footprint:\s+([\d.]+)\s*([KMG])", report)
    if not match:
        raise ValueError("vmmap did not report a physical footprint")
    return float(match[1]) * {"K": 1, "M": 1024, "G": 1024 ** 2}[match[2]]


def parse_cpu_seconds(value):
    """Seconds from a `ps -o time` field: [[DD-]HH:]MM:SS[.ss]."""
    text = value.strip()
    match = re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)", text)
    if not match:
        raise ValueError(f"unrecognized ps time field: {value!r}")
    days, hours, minutes, seconds = match.groups()
    return (int(days or 0) * 86400 + int(hours or 0) * 3600 + int(minutes) * 60 + float(seconds))


def snapshot_flags(data):
    """The eight state flags a snapshot carries, for either protocol version."""
    if len(data) < 12:
        raise ValueError("snapshot too short to carry state flags")
    return {name: bool(data[4 + index]) for index, name in enumerate(FLAG_NAMES)}


def check_sensors(flags, where):
    """A measurement is only comparable on a machine whose sensors the core can read."""
    if not flags["supported"] or not flags["profiles_valid"]:
        raise RuntimeError(f"{where}: unsupported hardware or invalid sensor profiles; nothing comparable to measure")


def check_power_unchanged(start, end, where):
    """The core must never have taken power ownership, and the machine must not
    have changed Low Power profiles mid-run: either one changes the polling cadence and
    invalidates the pairing."""
    if start["owns"] or start["active"] or end["owns"] or end["active"]:
        raise RuntimeError(f"{where}: the fixture reported power ownership; the measurement is not read-only")
    for flag in ("battery", "charger"):
        if start[flag] != end[flag]:
            raise RuntimeError(f"{where}: Low Power profile changed mid-window ({flag}); rerun on stable power")


def check_temperatures(data):
    """Both protocols place twenty Celsius readings at byte 272; require a cool
    sample so a missing sensor or near-hot cadence is not mistaken for idle work."""
    values = struct.unpack_from("<20d", data, 272)
    valid = [value for value in values if math.isfinite(value) and value > 0]
    if not valid or max(valid) >= 75:
        raise RuntimeError("benchmark requires valid CPU readings below 75°C")


def summarize(records):
    """Median per revision and phase, and the current-minus-baseline deltas."""
    if not records:
        raise ValueError("no measurements to summarize")
    phases, medians = [], {}
    for record in records:
        if record["phase"] not in phases:
            phases.append(record["phase"])
        medians.setdefault((record["revision"], record["phase"]), []).append(record)
    summary = {"phases": [], "trials": len({r["trial"] for r in records})}
    for phase in phases:
        entry = {"phase": phase}
        for revision in ("baseline", "current"):
            samples = medians.get((revision, phase))
            if not samples:
                raise ValueError(f"no {revision} samples for phase {phase}")
            entry[revision] = {
                "cpu_seconds": statistics.median(s["cpu_seconds"] for s in samples),
                "footprint_KiB": statistics.median(s["footprint_KiB"] for s in samples),
                "window_seconds": statistics.median(s["window_seconds"] for s in samples),
                "samples": len(samples),
            }
        entry["delta"] = {
            "cpu_seconds": entry["current"]["cpu_seconds"] - entry["baseline"]["cpu_seconds"],
            "footprint_KiB": entry["current"]["footprint_KiB"] - entry["baseline"]["footprint_KiB"],
        }
        summary["phases"].append(entry)
    return summary


def render_markdown(summary, metadata):
    """A summary a reader can check without rerunning it: identity first, then numbers."""
    lines = [
        "# Faux Fan core benchmark",
        "",
        f"- Baseline: `{metadata['baseline']['ref']}` = {metadata['baseline']['commit']}"
        f" — {metadata['baseline']['subject']}",
        f"- Current: worktree at {metadata['current']['commit']}"
        f" ({'dirty' if metadata['current']['dirty'] else 'clean'})",
        f"- Trials: {summary['trials']} paired, alternating which revision runs first",
        f"- Toolchain: {metadata['toolchain']['swift']}",
        f"- Host: {metadata['host']['model']} / {metadata['host']['arch']} / {metadata['host']['os']}",
        "",
        "| Phase | Revision | CPU s (median) | Footprint MiB (median) | Window s |",
        "| --- | --- | --- | --- | --- |",
    ]
    for entry in summary["phases"]:
        for revision in ("baseline", "current"):
            value = entry[revision]
            lines.append(
                f"| {entry['phase']} | {revision} | {value['cpu_seconds']:.2f} |"
                f" {value['footprint_KiB'] / 1024:.2f} | {value['window_seconds']:.1f} |")
    lines += ["", "| Phase | CPU s delta | Footprint MiB delta |", "| --- | --- | --- |"]
    for entry in summary["phases"]:
        lines.append(
            f"| {entry['phase']} | {entry['delta']['cpu_seconds']:+.2f} |"
            f" {entry['delta']['footprint_KiB'] / 1024:+.2f} |")
    lines += [
        "",
        "Deltas are current minus baseline; negative is an improvement.",
        "",
        f"{CPU_RESOLUTION_CAVEAT}",
        "",
        f"{MEMORY_NOTE}",
        "",
        "These are local measurements on one machine. They are not a CI threshold: "
        "rerun both sides yourself before drawing a release conclusion from them.",
        "",
    ]
    return "\n".join(lines)


def parse_arguments(argv):
    parser = argparse.ArgumentParser(
        description="Compare a trusted local Git revision's core with the current worktree.",
        epilog="The baseline revision is compiled and run. Only pass refs you trust in your own clone.")
    parser.add_argument("--baseline", required=True,
                        help="trusted local Git ref to compare against, for example HEAD or v0.1.1")
    parser.add_argument("--trials", type=int, default=3, help="paired trials, alternating order (default 3)")
    parser.add_argument("--warmup", type=float, default=20.0,
                        help="seconds to settle after each mode change before a window opens (default 20)")
    parser.add_argument("--hidden", type=float, default=60.0, help="hidden-mode window seconds (default 60)")
    parser.add_argument("--visible", type=float, default=30.0, help="visible-mode window seconds (default 30)")
    parser.add_argument("--output", type=Path, default=ROOT / ".build/core-benchmark",
                        help="directory for raw captures, results.json and summary.md")
    parser.add_argument("--keep-build", action="store_true",
                        help="keep the temporary archived sources and binaries instead of deleting them")
    options = parser.parse_args(argv)
    if options.trials < 1:
        parser.error("--trials must be at least 1")
    for name in ("warmup", "hidden", "visible"):
        if not math.isfinite(getattr(options, name)) or getattr(options, name) < 0:
            parser.error(f"--{name} must be finite and nonnegative")
    if options.hidden <= 0 or options.visible <= 0:
        parser.error("--hidden and --visible must be positive; a zero-length window measures nothing")
    return options


# --- Driving the machine ---

def git(*arguments):
    return subprocess.run(("git", *arguments), cwd=ROOT, check=True, text=True, capture_output=True).stdout


def tool(*arguments):
    return subprocess.run(arguments, cwd=ROOT, check=True, text=True, capture_output=True).stdout


def resolve_baseline(ref):
    """Refuse anything that is not already an object in this clone. The revision's
    code is built and executed, so it has to be one the developer already has."""
    try:
        commit = git("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").strip()
    except subprocess.CalledProcessError:
        commit = ""
    if not commit:
        raise SystemExit(f"measure-core: '{ref}' is not a commit in this clone")
    return commit, git("log", "-1", "--format=%s", commit).strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()[:16]


def archive_baseline(commit, directory):
    """Copy the baseline's fixture sources out of Git, keeping the repository layout
    so both sides compile from an identically shaped tree."""
    names = git("ls-tree", "--name-only", commit, f"{CORE_DIRECTORY}/").split()
    paths = [name for name in names if name.endswith(".swift")] + list(SHARED_SOURCES)
    for path in paths:
        target = directory / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(git("show", f"{commit}:{path}"))
    (directory / "client.py").write_text(git("show", f"{commit}:Tests/CoreIntegrationTests.py"))
    return sorted(paths)


def copy_current(directory):
    paths = sorted(str(p.relative_to(ROOT)) for p in (ROOT / CORE_DIRECTORY).glob("*.swift"))
    paths += list(SHARED_SOURCES)
    for path in paths:
        target = directory / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / path, target)
    shutil.copyfile(ROOT / "Tests/CoreIntegrationTests.py", directory / "client.py")
    return sorted(paths)


def build(directory, paths, binary):
    sources = [str(directory / path) for path in paths]
    subprocess.run(["xcrun", "swiftc", *SWIFT_FLAGS, *sources, "-o", str(binary)],
                   cwd=directory, check=True, text=True)


def load_client(path, name):
    """Each revision speaks its own IPC protocol — 1 before the settings work, 2
    after — so each side is driven by the test client that shipped with it."""
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def measure(label, binary, client, options, captures):
    """One fixture run: enable, then a hidden and a visible window after warmup."""
    records = []
    with tempfile.TemporaryDirectory(prefix="ff-bench.", dir="/tmp") as directory:
        socket_path = str(Path(directory) / "core.sock")
        # An isolated socket and settings directory. A fixture build given no
        # settings location refuses to write one, so the real Application Support
        # file is never read, created or locked by a measurement.
        environment = {**os.environ, "FF_CONFIG_DIRECTORY": str(Path(directory) / "settings")}
        # Diagnostics go to a file, not a pipe: nothing reads the fixture while a
        # window is open, and a full pipe buffer would stall the process being timed.
        log = (captures / f"{label}.log").open("w")
        process = subprocess.Popen([str(binary), socket_path], env=environment,
                                   stdout=subprocess.DEVNULL, stderr=log)
        log.close()
        try:
            start = snapshot_flags(client.wait_request(socket_path, client.ENABLE, 10))
            check_sensors(start, label)
            check_power_unchanged(start, start, label)
            for phase, command, seconds in (("hidden", client.HIDDEN, options.hidden),
                                            ("visible", client.VISIBLE, options.visible)):
                client.request(socket_path, command)
                time.sleep(options.warmup)
                snapshot = client.request(socket_path, client.STATUS)
                check_temperatures(snapshot)
                opened = snapshot_flags(snapshot)
                check_sensors(opened, f"{label} {phase}")
                check_power_unchanged(start, opened, f"{label} {phase}")
                begin_cpu, begin_at = cpu_seconds(process.pid), time.monotonic()
                time.sleep(seconds)
                end_cpu, window = cpu_seconds(process.pid), time.monotonic() - begin_at
                report = tool("vmmap", "-summary", str(process.pid))
                (captures / f"{label}-{phase}.txt").write_text(report)
                snapshot = client.request(socket_path, client.STATUS)
                check_temperatures(snapshot)
                closed = snapshot_flags(snapshot)
                check_sensors(closed, f"{label} {phase}")
                check_power_unchanged(opened, closed, f"{label} {phase}")
                records.append({
                    "phase": phase,
                    "cpu_seconds": round(end_cpu - begin_cpu, 3),
                    "window_seconds": round(window, 3),
                    "footprint_KiB": parse_footprint_kib(report),
                    "flags": closed,
                })
        finally:
            stop(process, socket_path, client)
    return records


def cpu_seconds(pid):
    output = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], check=True, text=True, capture_output=True).stdout
    if not output.strip():
        raise RuntimeError(f"the fixture (pid {pid}) exited during a measurement window")
    return parse_cpu_seconds(output)


def stop(process, socket_path, client):
    if process.poll() is not None:
        return
    try:
        client.request(socket_path, client.STOP)
        process.wait(timeout=10)
    except Exception:
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def collect_metadata(ref, commit, subject, sources):
    status = git("status", "--porcelain")
    return {
        "baseline": {"ref": ref, "commit": commit, "subject": subject,
                     "trusted": "archived from this clone; built and executed as trusted local code"},
        "current": {"commit": git("rev-parse", "HEAD").strip(), "dirty": bool(status.strip()),
                    "status": status.splitlines()},
        "sources": sources,
        "toolchain": {"swift": tool("xcrun", "swiftc", "--version").splitlines()[0],
                      "flags": list(SWIFT_FLAGS)},
        "host": {"os": tool("sw_vers", "-productVersion").strip() + " " + tool("sw_vers", "-buildVersion").strip(),
                 "arch": tool("uname", "-m").strip(),
                 "model": tool("sysctl", "-n", "hw.model").strip(),
                 "cpu": tool("sysctl", "-n", "machdep.cpu.brand_string").strip()},
        "windows": None,
    }


def main(argv=None):
    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    options = parse_arguments(sys.argv[1:] if argv is None else argv)
    commit, subject = resolve_baseline(options.baseline)
    output = options.output
    captures = output / "raw"
    captures.mkdir(parents=True, exist_ok=True)

    workspace = Path(tempfile.mkdtemp(prefix="ff-bench-build.", dir="/tmp"))
    try:
        trees = {"baseline": workspace / "baseline", "current": workspace / "current"}
        paths = {"baseline": archive_baseline(commit, trees["baseline"]),
                 "current": copy_current(trees["current"])}
        clients, binaries = {}, {}
        for revision, tree in trees.items():
            binaries[revision] = tree / "read-only-core"
            print(f"building {revision} ({len(paths[revision])} sources)", flush=True)
            build(tree, paths[revision], binaries[revision])
            clients[revision] = load_client(tree / "client.py", f"ff_client_{revision}")

        metadata = collect_metadata(options.baseline, commit, subject, {
            revision: {path: digest(trees[revision] / path) for path in paths[revision]}
            for revision in trees})
        metadata["windows"] = {"trials": options.trials, "warmup_seconds": options.warmup,
                               "hidden_seconds": options.hidden, "visible_seconds": options.visible}
        (output / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")
        # The uncommitted work is part of what is being measured, so the exact
        # tracked-file diff is kept next to the numbers. Untracked sources are
        # identified by the per-file digests in metadata.json.
        (output / "current-diff.patch").write_text(git("diff", "HEAD"))

        records = []
        for trial in range(1, options.trials + 1):
            # Alternate which revision runs first so any drift in machine state
            # across a trial falls on both sides equally.
            order = ("baseline", "current") if trial % 2 else ("current", "baseline")
            for revision in order:
                label = f"{trial}-{revision}"
                print(f"trial {trial}: {revision}", flush=True)
                for record in measure(label, binaries[revision], clients[revision], options, captures):
                    records.append({"trial": trial, "revision": revision, **record})
                    print("  ", records[-1], flush=True)

        summary = summarize(records)
        (output / "results.json").write_text(json.dumps({"records": records, "summary": summary}, indent=2) + "\n")
        report = render_markdown(summary, metadata)
        (output / "summary.md").write_text(report)
        print("\n" + report)
        print(f"Raw captures, results.json and summary.md: {output}")
    finally:
        if options.keep_build:
            print(f"Kept temporary sources and binaries: {workspace}")
        else:
            shutil.rmtree(workspace, ignore_errors=True)


if __name__ == "__main__":
    main()
