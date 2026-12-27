import pathlib
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
RUNNER = REPO_ROOT / "scripts/testing/run-script-tests.py"


class RunScriptTestsRunnerTests(unittest.TestCase):
    def test_runs_multiple_modules_in_parallel_and_reports_total_count(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = pathlib.Path(tmp)
            (tests_dir / "test_alpha.py").write_text(
                "import unittest\n"
                "class AlphaTests(unittest.TestCase):\n"
                "    def test_one(self): self.assertEqual(1 + 1, 2)\n"
                "    def test_two(self): self.assertTrue(True)\n",
                encoding="utf-8",
            )
            (tests_dir / "test_beta.py").write_text(
                "import unittest\n"
                "class BetaTests(unittest.TestCase):\n"
                "    def test_three(self): self.assertEqual(2 * 3, 6)\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", str(tests_dir), "--jobs", "2"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Ran 3 tests across 2 modules", result.stderr)
            self.assertIn("OK", result.stderr)

    def test_propagates_failure_and_surfaces_module_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = pathlib.Path(tmp)
            (tests_dir / "test_ok.py").write_text(
                "import unittest\n"
                "class OkTests(unittest.TestCase):\n"
                "    def test_ok(self): pass\n",
                encoding="utf-8",
            )
            (tests_dir / "test_boom.py").write_text(
                "import unittest\n"
                "class BoomTests(unittest.TestCase):\n"
                "    def test_boom(self): self.fail('sentinel-failure')\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", str(tests_dir), "--jobs", "2"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("FAIL test_boom.py", result.stderr)
            self.assertIn("sentinel-failure", result.stderr)

    def test_fails_when_no_test_files_match(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", tmp, "--jobs", "2"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("No test files matched", result.stderr)

    def test_ignores_spoofed_stdout_summary_lines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = pathlib.Path(tmp)
            (tests_dir / "test_prints_zero.py").write_text(
                "import unittest\n"
                "class T(unittest.TestCase):\n"
                "    def test_ok(self):\n"
                "        print('Ran 0 tests in 0.000s')\n"
                "        self.assertTrue(True)\n",
                encoding="utf-8",
            )
            ok = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", str(tests_dir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("Ran 1 tests across 1 modules", ok.stderr)

        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = pathlib.Path(tmp)
            (tests_dir / "test_empty_spoof.py").write_text(
                "print('Ran 1 test in 0.001s')\n",
                encoding="utf-8",
            )
            bad = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", str(tests_dir)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("FAIL test_empty_spoof.py", bad.stderr)

    def test_accepts_module_level_skip_and_discovers_nested_packages(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = pathlib.Path(tmp)
            (tests_dir / "test_skip.py").write_text(
                "import unittest\n"
                "def setUpModule(): raise unittest.SkipTest('unavailable')\n"
                "class SkipTests(unittest.TestCase):\n"
                "    def test_one(self): pass\n",
                encoding="utf-8",
            )
            sub = tests_dir / "nested"
            sub.mkdir()
            (sub / "__init__.py").write_text("", encoding="utf-8")
            (sub / "test_inner.py").write_text(
                "import unittest\n"
                "class InnerTests(unittest.TestCase):\n"
                "    def test_inner(self): self.assertTrue(True)\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--start-dir", str(tests_dir), "--jobs", "2"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Ran 1 tests across 2 modules", result.stderr)


if __name__ == "__main__":
    unittest.main()
