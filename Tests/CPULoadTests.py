"""Brief real-process checks; no sustained load or hardware access."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/cpu-load.py'


class CPULoadTests(unittest.TestCase):
    def run_load(self, interrupted):
        process = subprocess.Popen(
            [sys.executable, str(SCRIPT), '--workers', '2', '--seconds', '0.5'],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            line = process.stdout.readline()
            self.assertTrue(line.startswith('CPU-load worker PIDs:'), line)
            pids = [int(value) for value in line.split(':')[1].split()]
            self.assertEqual(len(pids), 2)
            if interrupted:
                process.send_signal(signal.SIGTERM)
            output, errors = process.communicate(timeout=10)
            self.assertEqual(process.returncode, 130 if interrupted else 0, errors)
            self.assertIn('All CPU-load workers exited and were reaped.', output)
            for pid in pids:
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
        finally:
            if process.poll() is None:
                process.terminate()
            process.communicate(timeout=10)

    def test_normal_exit_reaps_workers(self):
        self.run_load(False)

    def test_termination_reaps_workers(self):
        self.run_load(True)

    def test_unbounded_duration_rejected(self):
        for seconds in ['0', '-1', 'nan', 'inf', '301']:
            result = subprocess.run([sys.executable, str(SCRIPT), '--seconds', seconds],
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 2)
