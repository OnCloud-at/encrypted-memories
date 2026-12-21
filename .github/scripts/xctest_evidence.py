#!/usr/bin/env python3
"""Read XCTest events and verify result bundles for test runs and runner startup failures.

Usage: xctest_evidence.py --check-run <bundle>
       xctest_evidence.py --check-bootstrap <bundle>
"""
import json
import pathlib
import re
import subprocess
import sys

# XCTest can mix a ResourcePermit diagnostic with a complete case record on the same line.
PERMIT_FIELDS = ("durationMs", "intent", "mode", "policyAdmitted", "reason", "waitMs", "workload", "yieldReason")
PERMIT_FIELD = "(?:" + "|".join(PERMIT_FIELDS) + ")=[\\w.-]+"
# Output can interleave at a field boundary or partway through the next field.
PERMIT_PARTIAL_FIELD = "(?:" + "|".join(sorted({field[:end] for field in PERMIT_FIELDS
                                              for end in range(1, len(field) + 1)}, key=lambda field: (-len(field), field))) + ")"
RESOURCE_PERMIT = (r"\[ResourcePermit\] action=(?:acquire|release|resume)"
                   rf"(?: {PERMIT_FIELD})*(?: {PERMIT_PARTIAL_FIELD})? ?")
QUALIFIED_CLASS = r"[\w-]+(?:\.[\w-]+)*"
CASE_ID = rf"Test Case '-\[(?P<klass>{QUALIFIED_CLASS}) (?P<method>[\w-]+)\]' "
CASE_EVENT = re.compile(CASE_ID + r"(?:(?P<start>started)\.|(?P<result>passed|failed|skipped) \([0-9.]+ seconds\)\.)"
                        + rf"(?:\s*{RESOURCE_PERMIT})?$")
PARALLEL_EVENT = re.compile(rf"Test case '(?P<klass>{QUALIFIED_CLASS})\.(?P<method>[\w-]+)\(\)' "
                            r"(?P<result>started|passed|failed|skipped) on '(?P<worker>[^']+)'"
                            r"(?: \([0-9.]+ seconds\))?$")
TIMESTAMP_PREFIX = re.compile(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)? +")
INTERLEAVED_RECORD = re.compile(rf"^{RESOURCE_PERMIT}(?=Test [Cc]ase\b|[◇✔━✘] |(?:xcodebuild: )?error: )")
PERMIT_QUOTE = re.compile(rf"^{RESOURCE_PERMIT}message: ")
EMBEDDED_CASE = re.compile(r"\bTest [Cc]ase '")
# The failure of an XCTest case: <file>:<line>: error: -[Module.Class method] : <message>
CASE_ERROR = re.compile(r": error: -\[(?P<name>[^\]]+)\] : ")
# An error that ends a run in any other way: a tool error at the start of a line (`error: Exited with unexpected signal code
# 11`), a compiler diagnostic (`<file>.<ext>:<line>:<column>: error: `) and a runtime trap (`Fatal error: `). The word
# `error:` alone is no error: the source line that a compiler warning quotes (`func f(error: any Error)`), the messages of
# CoreData and the names of tests with an `error` argument contain it, and the log holds them next to a passing run.
ERROR_DIAGNOSTIC = re.compile(r"^(?:xcodebuild: )?error: |\.\w+:\d+(?::\d+)?: error: |[Ff]atal error: |"
                              r"error: Exited with unexpected signal")
RUNNER_ERROR = re.compile(r"^[\w.-]+-Runner(?: \(\d+\))? encountered an error(?: \(.+\))?$")
CRASH_DIAGNOSTIC = re.compile(r"^\*\*\* (?:Terminating app\b|Signal \d+:|Program crashed\b)")
FAILED_TEST_RUN = re.compile(r"^\*\* TEST FAILED \*\*$|^Test Suite '.+' failed at |"
                             r"^Executed \d+ tests?, with [1-9]\d* failures?\b")
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
COUNTS = ("totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")


def plain(line):
    """The line without the colour codes of the compiler."""
    return COLOUR.sub("", line)


def record_text(line):
    line = TIMESTAMP_PREFIX.sub("", plain(line).lstrip(" \t"))
    return INTERLEAVED_RECORD.sub("", line)


def xctest_event(line):
    """Read one bounded case event. A diagnostic that quotes a verdict cannot provide one."""
    record = record_text(line)
    if not record.startswith(("Test Case", "Test case")):
        if not PERMIT_QUOTE.match(record) and EMBEDDED_CASE.search(record):
            raise ValueError("an unverified XCTest case record is embedded in another line")
        return None
    if match := CASE_EVENT.fullmatch(record):
        return (match["klass"], match["method"], None), match["result"] or "started"
    if match := PARALLEL_EVENT.fullmatch(record):
        return (match["klass"], match["method"], match["worker"]), match["result"]
    raise ValueError("a malformed XCTest case record")


def pair_xctest_event(case, result, opened):
    if result == "started":
        if case in opened:
            raise ValueError("a second XCTest start has no preceding result")
        opened.add(case)
        return
    if case not in opened:
        raise ValueError("an XCTest result has no preceding start on the same worker")
    opened.remove(case)


def case_results(text, *, require_complete=False):
    results, opened = {}, set()
    for line in text.splitlines():
        try:
            event = xctest_event(line)
            if event is None:
                continue
            case, result = event
            if require_complete:
                pair_xctest_event(case, result, opened)
        except ValueError:
            if require_complete:
                raise
            continue
        if result != "started":
            results.setdefault(case[:2], []).append(result)
    if require_complete and opened:
        raise ValueError("an XCTest start has no result")
    return results


class EvidenceError(Exception):
    pass


def read_summary(result, timeout=300):
    """Read the summary JSON from an existing result bundle."""
    if not result.is_dir():
        raise EvidenceError("There is no UI test result bundle, so no UI test ran.")
    command = ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        raise EvidenceError("xcresulttool could not be run.") from None
    if completed.returncode != 0:
        raise EvidenceError("xcresulttool could not read the result bundle.")
    try:
        return json.loads(completed.stdout)
    except ValueError:
        raise EvidenceError("The test summary is not valid JSON.") from None


def count(summary, key):
    value = summary.get(key)
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise EvidenceError(f"The test summary has no valid {key}.")
    return value


def summary_counts(summary):
    """Use the final counts. A device can count every iteration of the same case."""
    if not isinstance(summary, dict):
        raise EvidenceError("The test summary is not a JSON object.")
    total, passed, failed, skipped, expected = (count(summary, key) for key in COUNTS)
    if total != passed + failed + skipped + expected:
        raise EvidenceError("The counts do not satisfy executed = passed + failed + skipped + expected_failures.")
    if passed and not failed and summary.get("result") != "Passed":
        raise EvidenceError("The aggregate test result does not confirm the passing counts.")
    return total, passed, failed, skipped, expected


def configurations_agree(summary, counts):
    """If Xcode reports per-configuration counts, reject any disagreement with the aggregate."""
    configurations = summary.get("devicesAndConfigurations", [])
    if not isinstance(configurations, list) or not all(isinstance(item, dict) for item in configurations):
        return False
    return not configurations or all(sum(count(item, key) for item in configurations) == total
                                     for key, total in zip(COUNTS[1:], counts[1:]))


def confirms_bootstrap(summary, runner_errors):
    """Xcode can count a runner launch refusal as one failure, even before the first case."""
    if not isinstance(summary, dict) or len(runner_errors) != 1:
        return False
    counts = summary_counts(summary)
    if not configurations_agree(summary, counts):
        return False
    failures = summary.get("testFailures")
    if counts == (0, 0, 0, 0, 0):
        return summary.get("result") in ("Failed", "unknown") and failures == []
    if (summary.get("result") != "Failed" or counts != (1, 0, 1, 0, 0)
            or not isinstance(failures, list) or len(failures) != 1):
        return False
    failure = failures[0]
    if not isinstance(failure, dict):
        return False
    name = failure.get("testName")
    target = failure.get("targetName")
    message = failure.get("failureText")
    if not all(isinstance(value, str) and value for value in (name, target, message)):
        return False
    if name != failure.get("testIdentifierString") or not re.fullmatch(
            re.escape(target) + r"-Runner(?: \([0-9]+\))? encountered an error", name):
        return False
    # The wrapper already matched the permitted signatures. Require the exact same diagnostic.
    return runner_errors == {f"{name} ({message})"}


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--check-run":
        try:
            total, passed, failed, skipped, _ = summary_counts(read_summary(pathlib.Path(sys.argv[2])))
            if not passed or failed:
                raise EvidenceError(f"The test run has {passed} passes and {failed} failures.")
        except EvidenceError as error:
            print(f"[ios-tests] {error}", file=sys.stderr)
            return 1
        print(f"[ios-tests] executed tests: {total - skipped} ({total} in total, skipped ones included)")
        return 0
    if len(sys.argv) == 3 and sys.argv[1] == "--check-bootstrap":
        try:
            summary = read_summary(pathlib.Path(sys.argv[2]), timeout=30)
            if confirms_bootstrap(summary, {line.strip() for line in sys.stdin}):
                return 0
        except EvidenceError as error:
            print(error, file=sys.stderr)
        print("The UI result bundle does not confirm a runner startup failure. Keeping the original exit.", file=sys.stderr)
        return 1
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
