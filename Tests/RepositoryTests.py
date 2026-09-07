"""Checks for repository tooling; no hardware, credentials, or power writes."""
import runpy
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
valid_header = runpy.run_path(str(ROOT / "scripts/check-commits.py"))["valid_header"]


class RepositoryTests(unittest.TestCase):
    def test_conventional_headers(self):
        for header in ["feat: add headless mode", "fix(core): preserve ownership", "feat!: change the protocol", "refactor(ipc)!: version requests", "ci(deps): update actions"]:
            with self.subTest(header=header):
                self.assertTrue(valid_header(header))

    def test_invalid_headers(self):
        for header in ["", "update stuff", "Feat: uppercase type", "fix:", "fix:  double space", "fix(scope): ", "fix: first\nsecond", "chore: " + "a" * 100]:
            with self.subTest(header=header):
                self.assertFalse(valid_header(header))

    def test_release_tag_validation(self):
        for tag, accepted in [("v0.1.0", True), ("v1.2.3", True), ("1.2.3", False), ("v01.2.3", False), ("v1.2", False), ("v1.2.3-rc.1", False), ("v1.2.3/../../tmp", False)]:
            with self.subTest(tag=tag):
                result = subprocess.run(["bash", "scripts/package.sh", tag, "--check-tag"], cwd=ROOT, capture_output=True)
                self.assertEqual(result.returncode == 0, accepted, result.stderr.decode())


if __name__ == "__main__":
    unittest.main()
