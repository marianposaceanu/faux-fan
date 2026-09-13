"""Checks for the release-to-release benchmark tooling.

Parsing, validation and reporting only: no hardware, no builds, no fixture
processes, and deliberately no CPU or memory thresholds. A measured number is
not a pass/fail criterion, so nothing here asserts on one.
"""
import argparse
import contextlib
import importlib.util
import io
from pathlib import Path
import struct
import unittest

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("measure_core", ROOT / "scripts/measure-core.py")
measure = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(measure)


def snapshot(size, version, **flags):
    """A synthetic snapshot of either protocol; only the flag bytes matter here."""
    data = bytearray(size)
    data[0] = version
    for index, name in enumerate(measure.FLAG_NAMES):
        data[4 + index] = 1 if flags.get(name) else 0
    return bytes(data)


HEALTHY = dict(enabled=True, supported=True, profiles_valid=True, charger=True)


class FootprintTests(unittest.TestCase):
    def test_units(self):
        for report, expected in [("Physical footprint:         3.2M", 3.2 * 1024),
                                 ("Physical footprint:  912K", 912.0),
                                 ("Physical footprint: 1.5G", 1.5 * 1024 ** 2)]:
            with self.subTest(report=report):
                self.assertAlmostEqual(measure.parse_footprint_kib(report), expected)

    def test_picks_the_footprint_line(self):
        report = "ReadOnly portion of Libraries: 400M\nPhysical footprint:         5M\nPhysical footprint (peak): 9M\n"
        self.assertAlmostEqual(measure.parse_footprint_kib(report), 5 * 1024)

    def test_missing_footprint_is_an_error(self):
        for report in ["", "Physical footprint:\n", "Physical footprint: unknown\n", "Virtual size: 3.2M"]:
            with self.subTest(report=report):
                self.assertRaises(ValueError, measure.parse_footprint_kib, report)


class CPUTimeTests(unittest.TestCase):
    def test_formats(self):
        for field, expected in [("  0:00.02", 0.02), ("0:00.00", 0.0), ("1:02.50", 62.5),
                                ("10:00", 600.0), ("1:02:03", 3723.0), ("2-01:02:03", 176523.0)]:
            with self.subTest(field=field):
                self.assertAlmostEqual(measure.parse_cpu_seconds(field), expected)

    def test_invalid_fields(self):
        for field in ["", "   ", "none", "12", "1:2:3:4", "-1:00", "0:0x2"]:
            with self.subTest(field=field):
                self.assertRaises(ValueError, measure.parse_cpu_seconds, field)


class SnapshotTests(unittest.TestCase):
    def test_requires_cool_real_samples(self):
        for hottest in (0, float('nan'), 74.9, 75, 86):
            data = bytearray(1512)
            struct.pack_into('<d', data, 272, hottest)
            if hottest == 74.9:
                measure.check_temperatures(data)
            else:
                self.assertRaises(RuntimeError, measure.check_temperatures, data)

    def test_both_protocols_share_the_flag_offsets(self):
        for size, version in ((960, 1), (1512, 2)):
            with self.subTest(protocol=version):
                flags = measure.snapshot_flags(snapshot(size, version, **HEALTHY))
                self.assertEqual(flags, {name: HEALTHY.get(name, False) for name in measure.FLAG_NAMES})

    def test_short_snapshot_is_an_error(self):
        self.assertRaises(ValueError, measure.snapshot_flags, bytes(11))

    def test_sensor_state_must_be_usable(self):
        measure.check_sensors(measure.snapshot_flags(snapshot(1512, 2, **HEALTHY)), "current")
        for broken in ({**HEALTHY, "supported": False}, {**HEALTHY, "profiles_valid": False}):
            with self.subTest(broken=broken):
                flags = measure.snapshot_flags(snapshot(1512, 2, **broken))
                self.assertRaises(RuntimeError, measure.check_sensors, flags, "current")

    def test_power_ownership_invalidates_a_run(self):
        healthy = measure.snapshot_flags(snapshot(1512, 2, **HEALTHY))
        for broken in ({**HEALTHY, "owns": True}, {**HEALTHY, "active": True}):
            with self.subTest(broken=broken):
                flags = measure.snapshot_flags(snapshot(1512, 2, **broken))
                self.assertRaises(RuntimeError, measure.check_power_unchanged, healthy, flags, "current")

    def test_power_source_change_invalidates_a_run(self):
        start = measure.snapshot_flags(snapshot(1512, 2, **HEALTHY))
        end = measure.snapshot_flags(snapshot(1512, 2, **{**HEALTHY, "charger": False, "battery": True}))
        self.assertRaises(RuntimeError, measure.check_power_unchanged, start, end, "current")
        measure.check_power_unchanged(start, start, "current")


def record(trial, revision, phase, cpu, kib):
    return {"trial": trial, "revision": revision, "phase": phase,
            "cpu_seconds": cpu, "footprint_KiB": kib, "window_seconds": 60.0}


class SummaryTests(unittest.TestCase):
    def setUp(self):
        self.records = [
            record(1, "baseline", "hidden", 0.10, 3000), record(1, "current", "hidden", 0.04, 2400),
            record(2, "baseline", "hidden", 0.30, 3200), record(2, "current", "hidden", 0.06, 2600),
            record(3, "baseline", "hidden", 0.20, 3100), record(3, "current", "hidden", 0.05, 2500),
        ]

    def test_medians_and_deltas(self):
        summary = measure.summarize(self.records)
        self.assertEqual(summary["trials"], 3)
        hidden = summary["phases"][0]
        self.assertEqual(hidden["phase"], "hidden")
        self.assertAlmostEqual(hidden["baseline"]["cpu_seconds"], 0.20)
        self.assertAlmostEqual(hidden["current"]["cpu_seconds"], 0.05)
        self.assertAlmostEqual(hidden["delta"]["cpu_seconds"], -0.15)
        self.assertAlmostEqual(hidden["delta"]["footprint_KiB"], -600)
        self.assertEqual(hidden["current"]["samples"], 3)

    def test_median_resists_a_single_outlier(self):
        noisy = self.records + [record(4, "baseline", "hidden", 40.0, 3100),
                                record(4, "current", "hidden", 0.05, 2500)]
        self.assertAlmostEqual(measure.summarize(noisy)["phases"][0]["baseline"]["cpu_seconds"], 0.25)

    def test_phases_keep_their_first_seen_order(self):
        both = self.records + [record(1, "baseline", "visible", 1.0, 3300),
                               record(1, "current", "visible", 0.5, 2700)]
        self.assertEqual([p["phase"] for p in measure.summarize(both)["phases"]], ["hidden", "visible"])

    def test_an_unpaired_phase_is_an_error(self):
        self.assertRaises(ValueError, measure.summarize, self.records[:1])
        self.assertRaises(ValueError, measure.summarize, [])


class ReportTests(unittest.TestCase):
    metadata = {
        "baseline": {"ref": "HEAD", "commit": "0395c58", "subject": "fix(app): handle unreachable core"},
        "current": {"commit": "0395c58", "dirty": True},
        "toolchain": {"swift": "swift-driver version: 1.0"},
        "host": {"model": "Mac15,12", "arch": "arm64", "os": "13.7 22H123"},
    }

    def report(self):
        records = [record(1, "baseline", "hidden", 0.2, 3100), record(1, "current", "hidden", 0.05, 2500)]
        return measure.render_markdown(measure.summarize(records), self.metadata)

    def test_report_states_identity_and_caveats(self):
        text = self.report()
        for expected in ["0395c58", "fix(app): handle unreachable core", "dirty", "Mac15,12",
                         "swift-driver version: 1.0", "current minus baseline"]:
            with self.subTest(expected=expected):
                self.assertIn(expected, text)
        self.assertIn("ps -o time", text)
        self.assertIn("physical footprint", text)
        self.assertIn("not resident set size", text)
        self.assertIn("not a CI threshold", text)

    def test_report_shows_signed_deltas_in_mib(self):
        text = self.report()
        self.assertIn("| hidden | -0.15 | -0.59 |", text)
        self.assertIn("| hidden | baseline | 0.20 | 3.03 | 60.0 |", text)

    def test_report_reports_no_percentages(self):
        # A percentage change on a near-idle CPU figure reads as precision the
        # measurement does not have, so the report deliberately has none.
        self.assertNotIn("%", self.report())


class ArgumentTests(unittest.TestCase):
    def parse(self, *argv):
        return measure.parse_arguments(list(argv))

    def test_defaults(self):
        options = self.parse("--baseline", "v0.1.1")
        self.assertEqual((options.trials, options.warmup, options.hidden, options.visible),
                         (3, 20.0, 60.0, 30.0))
        self.assertEqual(options.output, ROOT / ".build/core-benchmark")
        self.assertFalse(options.keep_build)

    def test_overrides(self):
        options = self.parse("--baseline", "HEAD", "--trials", "1", "--hidden", "5",
                             "--visible", "2", "--warmup", "0", "--keep-build", "--output", "/tmp/x")
        self.assertEqual((options.trials, options.hidden, options.visible, options.warmup), (1, 5.0, 2.0, 0.0))
        self.assertTrue(options.keep_build)
        self.assertEqual(options.output, Path("/tmp/x"))

    def test_invalid_arguments(self):
        for argv in [[], ["--trials", "3"], ["--baseline", "HEAD", "--trials", "0"],
                     ["--baseline", "HEAD", "--trials", "-1"], ["--baseline", "HEAD", "--hidden", "0"],
                     ["--baseline", "HEAD", "--visible", "0"], ["--baseline", "HEAD", "--warmup", "-1"],
                     ["--baseline", "HEAD", "--hidden", "soon"],
                     ["--baseline", "HEAD", "--hidden", "nan"],
                     ["--baseline", "HEAD", "--warmup", "inf"]]:
            with self.subTest(argv=argv):
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertRaises(SystemExit, measure.parse_arguments, argv)


class ConfigurationTests(unittest.TestCase):
    def test_build_flags_match_the_shipped_core(self):
        """A benchmark built differently from the shipped core measures the compiler."""
        script = (ROOT / "scripts/build-core.sh").read_text()
        for flag in ("-swift-version 6", "-strict-concurrency=complete", "-Osize", "-whole-module-optimization"):
            with self.subTest(flag=flag):
                self.assertIn(flag, script)
        flags = " ".join(measure.SWIFT_FLAGS)
        self.assertIn("-Osize -whole-module-optimization", flags)
        self.assertIn("-target arm64-apple-macosx26.0", flags)
        self.assertIn("-D CORE_READ_ONLY", flags)

    def test_only_read_only_fixture_sources_are_built(self):
        """Never the AppKit UI, and never a build without the read-only guard."""
        self.assertNotIn("-D CORE_TESTING", " ".join(measure.SWIFT_FLAGS))
        for source in measure.SHARED_SOURCES:
            self.assertTrue((ROOT / source).exists(), source)


if __name__ == "__main__":
    unittest.main()
