#!/usr/bin/env python3
"""Run Python script test modules concurrently in isolated unittest subprocesses."""
from __future__ import annotations

import argparse
import concurrent.futures
import fnmatch
import os
from pathlib import Path
import re
import subprocess
import sys
import time


RAN_TESTS_PATTERN = re.compile(r"^Ran (\d+) tests? in ", re.MULTILINE)
OK_SKIPPED_PATTERN = re.compile(r"^OK \(skipped=\d+\)\s*$", re.MULTILINE)


def default_job_count() -> int:
    configured = os.environ.get("MACTOOLS_SCRIPT_TEST_JOBS", "").strip()
    if configured:
        try:
            parsed = int(configured)
            if parsed >= 1:
                return parsed
        except ValueError:
            pass
    return max(1, min(8, os.cpu_count() or 4))


def discover_test_files(start_dir: Path, pattern: str) -> list[Path]:
    files: list[Path] = []
    for current, dirs, filenames in os.walk(start_dir):
        current_path = Path(current)
        dirs[:] = sorted(
            name
            for name in dirs
            if name != "__pycache__"
            and not name.startswith(".")
            and (current_path / name / "__init__.py").is_file()
        )
        for name in filenames:
            if fnmatch.fnmatch(name, pattern):
                candidate = current_path / name
                if candidate.is_file():
                    files.append(candidate)
    files.sort(key=lambda path: (-path.stat().st_size, path.relative_to(start_dir).as_posix()))
    return files


def run_module(start_dir: Path, test_file: Path) -> tuple[str, int, int, bool, str, str, float]:
    started = time.perf_counter()
    completed = subprocess.run(
        [
            sys.executable,
            "-m",
            "unittest",
            "discover",
            "-s",
            str(test_file.parent),
            "-t",
            str(start_dir),
            "-p",
            test_file.name,
        ],
        capture_output=True,
        text=True,
    )
    elapsed = time.perf_counter() - started
    matches = list(RAN_TESTS_PATTERN.finditer(completed.stderr))
    test_count = int(matches[-1].group(1)) if matches else 0
    module_skipped = bool(OK_SKIPPED_PATTERN.search(completed.stderr))
    label = test_file.relative_to(start_dir).as_posix()
    return (
        label,
        completed.returncode,
        test_count,
        module_skipped,
        completed.stdout,
        completed.stderr,
        elapsed,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--start-dir", default="scripts/tests")
    parser.add_argument("--pattern", default="test_*.py")
    parser.add_argument("--jobs", type=int, default=default_job_count())
    args = parser.parse_args(argv)

    if args.jobs < 1:
        print("--jobs must be at least 1", file=sys.stderr)
        return 2

    start_dir = Path(args.start_dir)
    if not start_dir.is_dir():
        print(f"Test directory not found: {start_dir}", file=sys.stderr)
        return 1

    test_files = discover_test_files(start_dir, args.pattern)
    if not test_files:
        print(f"No test files matched {args.pattern!r} in {start_dir}", file=sys.stderr)
        return 1

    started = time.perf_counter()
    workers = min(args.jobs, len(test_files))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as executor:
        results = list(executor.map(lambda path: run_module(start_dir, path), test_files))

    total_tests = 0
    failures: list[tuple[str, int, int, bool, str, str, float]] = []
    for result in sorted(results, key=lambda item: item[0]):
        _, returncode, test_count, module_skipped, _, _, _ = result
        total_tests += test_count
        if returncode != 0 or (test_count == 0 and not module_skipped):
            failures.append(result)

    elapsed = time.perf_counter() - started
    for name, returncode, test_count, _, stdout, stderr, duration in failures:
        print(
            f"FAIL {name} (rc={returncode}, tests={test_count}, {duration:.2f}s)",
            file=sys.stderr,
        )
        if stdout.strip():
            print(stdout.rstrip(), file=sys.stderr)
        if stderr.strip():
            print(stderr.rstrip(), file=sys.stderr)

    status = "FAILED" if failures else "OK"
    print(
        f"Ran {total_tests} tests across {len(test_files)} modules in {elapsed:.3f}s\n\n{status}",
        file=sys.stderr,
    )
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
