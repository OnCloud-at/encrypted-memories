from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]

# One line per command: the tool, then its arguments, as the stubs record them.
PHASES = [
    "Apple Vision SDK surface",
    "upgrade fixture release catalog",
    "EncryptedMemoriesKit",
    "vendored sdk-swift",
]

STUB = """#!/bin/bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
if [[ -n "${STUB_FAIL_MATCH:-}" && "$*" == *"$STUB_FAIL_MATCH"* ]]; then
  exit "${STUB_FAIL_CODE:-1}"
fi
"""

# A swift test stub for the retry cases: the n-th `swift test` call prints swift-n.out and exits with swift-n.code. The python3
# stub runs the real retry helper and records every other call.
RETRY_XCRUN = """#!/bin/bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
if [[ "$*" == "swift test"* ]]; then
  n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/count"
  [[ -f "$STUB_DIR/swift-$n.out" ]] && cat "$STUB_DIR/swift-$n.out"
  exit "$(cat "$STUB_DIR/swift-$n.code" 2>/dev/null || echo 0)"
fi
"""
RETRY_PYTHON = """#!/bin/bash
if [[ "$1" == *package_test_retry.py ]]; then exec "$REAL_PYTHON" "$@"; fi
echo "$(basename "$0") $*" >> "$STUB_LOG"
"""
XCTEST_FAILURE = """Test Case '-[Kit.TimingTests testTick]' started.
/work/TimingTests.swift:15: error: -[Kit.TimingTests testTick] : XCTAssertEqual failed
Test Case '-[Kit.TimingTests testTick]' failed (0.002 seconds).
"""
XCTEST_PASS = "Test Case '-[Kit.TimingTests testTick]' passed (0.001 seconds).\n"
REPEAT = "--repeat-until pass --maximum-repetitions 2"


class VerifyTestsScriptTests(unittest.TestCase):
    """Runs scripts/verify-tests.sh in a copy of its tree with stubbed tools."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="verify-tests-script-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = self.tmp / "repo"
        (self.root / "scripts" / "tests").mkdir(parents=True)
        (self.root / "Vendor" / "sdk-swift").mkdir(parents=True)
        (self.root / "Vendor" / "sdk-swift" / "Package.swift").write_text("")
        for name in ("verify-tests.sh", "build-paths.sh"):
            shutil.copy(REPO / "scripts" / name, self.root / "scripts" / name)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for tool in ("python3", "xcrun"):
            stub = self.bin / tool
            stub.write_text(STUB)
            stub.chmod(0o755)
        self.log = self.tmp / "stub.log"
        (self.root / ".github" / "scripts").mkdir(parents=True)
        shutil.copy(REPO / ".github" / "scripts" / "package_test_retry.py", self.root / ".github" / "scripts")

    def use_retry_stubs(self, swift: dict[int, tuple[int, str]]) -> None:
        """Replace the stubs: swift maps the number of a `swift test` call to its exit code and output."""
        (self.bin / "xcrun").write_text(RETRY_XCRUN)
        (self.bin / "python3").write_text(RETRY_PYTHON)
        self.stub_dir = self.tmp / "stub"
        self.stub_dir.mkdir()
        for number, (code, output) in swift.items():
            (self.stub_dir / f"swift-{number}.code").write_text(str(code))
            (self.stub_dir / f"swift-{number}.out").write_text(output)

    def run_script(self, **extra: str) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(self.tmp / "home"),
            "ENCRYPTED_MEMORIES_BUILD_ROOT": str(self.tmp / "build"),
            "DEVELOPER_DIR": str(self.tmp / "developer"),
            "STUB_LOG": str(self.log),
        }
        if hasattr(self, "stub_dir"):
            env.update({"STUB_DIR": str(self.stub_dir), "REAL_PYTHON": sys.executable})
        env.update(extra)
        return subprocess.run(
            ["bash", str(self.root / "scripts" / "verify-tests.sh")],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    def invocations(self) -> list[str]:
        if not self.log.exists():
            return []
        text = self.log.read_text().replace(str(self.root), "<root>").replace(str(self.tmp / "build"), "<build>")
        return text.splitlines()

    def markers(self, output: str) -> list[tuple[str, str, int | None]]:
        found: list[tuple[str, str, int | None]] = []
        for line in output.splitlines():
            start = re.fullmatch(r"\[tests\] start: (.+)", line)
            end = re.fullmatch(r"\[tests\] end: (.+) after (\d+) s \(exit (\d+)\)", line)
            if start:
                found.append(("start", start.group(1), None))
            if end:
                found.append(("end", end.group(1), int(end.group(3))))
        return found

    def test_runs_every_phase_in_order_and_marks_each_one(self) -> None:
        result = self.run_script()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.invocations(),
            [
                "python3 <root>/scripts/verify-apple-vision-sdk-surface.py",
                "python3 <root>/scripts/tests/test_upgrade_fixture_corpus.py",
                "xcrun swift test --package-path <root>/Packages/EncryptedMemoriesKit"
                " --scratch-path <build>/SPM.noindex"
                " --cache-path <build>/SwiftPMCache.noindex"
                " --force-resolved-versions --no-parallel",
                "xcrun swift test --package-path <root>/Vendor/sdk-swift"
                " --scratch-path <build>/SDK.noindex"
                " --cache-path <build>/SwiftPMCache.noindex"
                " --force-resolved-versions --no-parallel",
            ],
        )
        expected = [(kind, name, 0 if kind == "end" else None) for name in PHASES for kind in ("start", "end")]
        self.assertEqual(self.markers(result.stdout), expected)
        self.assertRegex(result.stdout, r"\[tests\] all package suites passed\n\[tests\] total: \d+ s\n")
        self.assertNotIn("skipped", result.stdout)

    def test_the_switch_skips_only_the_sdk_pass_and_says_so(self) -> None:
        result = self.run_script(ENCRYPTED_MEMORIES_SKIP_SDK_TESTS="1")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([line.split(" --")[0] for line in self.invocations()], [
            "python3 <root>/scripts/verify-apple-vision-sdk-surface.py",
            "python3 <root>/scripts/tests/test_upgrade_fixture_corpus.py",
            "xcrun swift test",
        ])
        self.assertIn("Packages/EncryptedMemoriesKit", self.invocations()[2])
        self.assertEqual(self.markers(result.stdout), [(kind, name, 0 if kind == "end" else None)
                                                       for name in PHASES[:3] for kind in ("start", "end")])
        self.assertIn("[tests] skipped: vendored sdk-swift", result.stdout)
        self.assertIn("[tests] package suites passed; vendored sdk-swift NOT run\n", result.stdout)
        self.assertNotIn("all package suites passed", result.stdout)

    def test_an_empty_switch_runs_every_phase(self) -> None:
        result = self.run_script(ENCRYPTED_MEMORIES_SKIP_SDK_TESTS="")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.invocations()), 4)
        self.assertIn("all package suites passed", result.stdout)

    def test_ci_runs_every_phase_and_refuses_the_switch(self) -> None:
        for ci in ({"CI": "true"}, {"GITHUB_ACTIONS": "true"}, {"CI": "true", "GITHUB_ACTIONS": "true"}):
            with self.subTest(ci=ci, switch=False):
                self.log.unlink(missing_ok=True)
                result = self.run_script(**ci)

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(self.invocations()), 4)
                self.assertIn("all package suites passed", result.stdout)
            with self.subTest(ci=ci, switch=True):
                self.log.unlink(missing_ok=True)
                shutil.rmtree(self.tmp / "build", ignore_errors=True)
                result = self.run_script(ENCRYPTED_MEMORIES_SKIP_SDK_TESTS="1", **ci)

                self.assertEqual(result.returncode, 64, result.stdout)
                self.assertIn("local runs only", result.stderr)
                self.assertEqual(self.invocations(), [])
                self.assertEqual(self.markers(result.stdout), [])
                self.assertFalse((self.tmp / "build").exists(), "the refusal comes before the build lock")

    def test_any_other_switch_value_is_an_error_before_any_phase(self) -> None:
        for value in ("0", "true", "yes", "1 ", "11"):
            with self.subTest(value=value):
                self.log.unlink(missing_ok=True)
                result = self.run_script(ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=value)

                self.assertEqual(result.returncode, 64, result.stdout)
                self.assertIn("must be unset, empty or 1", result.stderr)
                self.assertEqual(self.invocations(), [])
                self.assertEqual(self.markers(result.stdout), [])

    def test_a_failing_phase_still_ends_a_skipping_run_with_its_exit_status(self) -> None:
        result = self.run_script(
            ENCRYPTED_MEMORIES_SKIP_SDK_TESTS="1", STUB_FAIL_MATCH="Packages/EncryptedMemoriesKit", STUB_FAIL_CODE="7")

        self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
        self.assertEqual(self.markers(result.stdout)[-1], ("end", "EncryptedMemoriesKit", 7))
        self.assertNotIn("package suites passed", result.stdout)
        self.assertNotIn("skipped", result.stdout)

    def test_a_failing_phase_ends_the_script_with_its_exit_status(self) -> None:
        failing = {
            "Apple Vision SDK surface": "verify-apple-vision-sdk-surface.py",
            "upgrade fixture release catalog": "test_upgrade_fixture_corpus.py",
            "EncryptedMemoriesKit": "Packages/EncryptedMemoriesKit",
            "vendored sdk-swift": "Vendor/sdk-swift",
        }
        for index, name in enumerate(PHASES):
            with self.subTest(phase=name):
                self.log.unlink(missing_ok=True)
                result = self.run_script(STUB_FAIL_MATCH=failing[name], STUB_FAIL_CODE="7")

                self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
                self.assertEqual(len(self.invocations()), index + 1)
                markers = self.markers(result.stdout)
                self.assertEqual(markers[-1], ("end", name, 7))
                self.assertEqual(len(markers), 2 * (index + 1))
                self.assertNotIn("all package suites passed", result.stdout)

    def test_a_missing_sdk_checkout_stops_before_any_phase(self) -> None:
        (self.root / "Vendor" / "sdk-swift" / "Package.swift").unlink()

        for switch in ("", "1"):
            with self.subTest(switch=switch):
                result = self.run_script(ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=switch)

                self.assertEqual(result.returncode, 66)
                self.assertEqual(self.invocations(), [])
                self.assertEqual(self.markers(result.stdout), [])


    def swift_calls(self) -> list[str]:
        return [line.split(" --package-path ")[0] + " " + line.split(" --force-resolved-versions ")[-1]
                for line in self.invocations() if line.startswith("xcrun swift test")]

    def test_the_retry_is_off_without_the_switch_and_a_local_run_keeps_its_arguments(self) -> None:
        self.use_retry_stubs({1: (0, "")})
        result = self.run_script()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.swift_calls(), ["xcrun swift test --no-parallel"] * 2)

    def test_the_switch_repeats_swift_testing_in_both_packages_and_runs_nothing_more_when_all_pass(self) -> None:
        self.use_retry_stubs({1: (0, ""), 2: (0, "")})
        result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS="1")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.swift_calls(), [f"xcrun swift test --no-parallel {REPEAT}"] * 2)
        self.assertIn("no test passed only on a retry", result.stdout)

    def test_a_failed_xctest_case_runs_once_more_and_passes_the_phase_when_it_passes(self) -> None:
        self.use_retry_stubs({1: (1, XCTEST_FAILURE), 2: (0, XCTEST_PASS)})
        result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS="1")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.swift_calls()[:2], [
            f"xcrun swift test --no-parallel {REPEAT}",
            r"xcrun swift test --no-parallel --skip-build --filter ^Kit\.TimingTests/testTick$",
        ])
        self.assertEqual(len(self.swift_calls()), 3)
        self.assertIn("- Kit.TimingTests testTick (XCTest)", result.stdout)
        self.assertIn("all package suites passed", result.stdout)

    def test_a_case_that_fails_again_fails_the_phase_with_the_exit_status_of_the_second_run(self) -> None:
        self.use_retry_stubs({1: (1, XCTEST_FAILURE), 2: (3, XCTEST_FAILURE)})
        result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS="1")

        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertEqual(self.markers(result.stdout)[-1], ("end", "EncryptedMemoriesKit", 3))
        self.assertEqual(len(self.swift_calls()), 2, "the sdk phase never starts")
        self.assertNotIn("all package suites passed", result.stdout)

    def test_a_crash_a_failed_swift_testing_test_and_a_build_error_are_never_retried(self) -> None:
        cases = {
            "crash next to a failed case": XCTEST_FAILURE + "error: Exited with unexpected signal code 11\n",
            "failed Swift Testing test": XCTEST_FAILURE + "✘ Test red() failed after 0.001 seconds with 1 issue.\n",
            "build error": "/work/Model.swift:4:7: error: cannot find 'x' in scope\n",
            "no output": "",
        }
        for name, output in cases.items():
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                shutil.rmtree(self.tmp / "stub", ignore_errors=True)
                self.use_retry_stubs({1: (5, output)})
                result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS="1")

                self.assertEqual(result.returncode, 5, result.stdout + result.stderr)
                self.assertEqual(len(self.swift_calls()), 1, "no second run")
                self.assertIn("not retried", result.stderr)

    def test_any_other_retry_value_is_an_error_before_any_phase(self) -> None:
        for value in ("2", "true", "yes", "1 "):
            with self.subTest(value=value):
                self.log.unlink(missing_ok=True)
                result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS=value)

                self.assertEqual(result.returncode, 64, result.stdout)
                self.assertIn("must be unset, empty, 0 or 1", result.stderr)
                self.assertEqual(self.invocations(), [])
        result = self.run_script(ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS="0")
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    os.environ.setdefault("LC_ALL", "C")
    unittest.main()
