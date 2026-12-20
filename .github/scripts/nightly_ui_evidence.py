#!/usr/bin/env python3
"""Write the evidence file of a nightly UI test job and fail unless UI tests really ran (#1134, read by #1166).

Usage: nightly_ui_evidence.py --job <job> --result <bundle> --run-id <id> --run-attempt <n>
           --commit <sha> --checkout-head <sha> --out <file>
       nightly_ui_evidence.py --check-bootstrap <bundle>
       nightly_ui_evidence.py --check-run <bundle>

The second form only checks a failed launch. It reads the wrapper's matched runner errors from stdin.
It writes no evidence and succeeds only when the bundle confirms that no test case ran.
The third form checks the final counts and verdict for hosted tests or UI tests without writing evidence.

The script reads the summary of the result bundle with `xcrun xcresulttool get test-results summary`
from the selected Xcode. The evidence file is schema 1:
  {"schema": 1, "job": "default-simulator" | "iphone-duo", "run_id": N, "run_attempt": N, "commit": "<40 hex>",
   "simulator": {"name": "<device name>", "os": "<OS version>"},
   "executed": N, "passed": N, "failed": N, "skipped": N, "expected_failures": N, "ok": true | false}

Counts. `executed` is the number of tests that the result bundle reports, skipped tests included. The invariant
  executed = passed + failed + skipped + expected_failures
must hold; the script fails and writes no evidence when it does not. An expected failure is no pass.
`ok` requires passed > 0, failed == 0 and the overall result Passed.
The exit status is 0 only when `ok` is true. `executed` does not mean that tests ran: it counts skipped tests too, so a
reader checks `passed`.

Limit of `ok`. It judges the result bundle only. A job can still fail after a clean bundle, for example when the test
script exits non-zero after the last test or when a later step fails. A reader such as the release gate (#1166) must
require `ok` together with the conclusion `success` of the same job, run id and attempt.

Identity. `run_id` and `run_attempt` are GITHUB_RUN_ID and GITHUB_RUN_ATTEMPT (positive whole numbers, no leading
zero). A rerun keeps `run_id`, raises `run_attempt` and keeps `commit`. The artifact API has no attempt field, so the
attempt exists only in this file; a reader compares it with the attempt that it judges.
No evidence file exists after a run that could not establish the commit, exactly one simulator or consistent counts;
an old file at the output path is removed first.
"""
import argparse
import json
import os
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

JOBS = ("default-simulator", "iphone-duo")
COUNTS = ("totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")
SHA = re.compile(r"[0-9a-f]{40}")
NUMBER = re.compile(r"[1-9][0-9]*")
# The annotation with the names of the failed tests stays short enough for the check-run annotation limit.
MAX_FAILED_NAMES = 30
# A run that ends without a usable result bundle gets these causes. ci_failure_kind.py reads them to tell a step time
# limit that killed the tests from a real failure, so the texts stay in this one place.
NO_BUNDLE = "There is no UI test result bundle, so no UI test ran."
UNREADABLE_BUNDLE = "xcresulttool could not read the result bundle."
NO_EVIDENCE = "The nightly run has no evidence for"


class EvidenceError(Exception):
    pass


def read_summary(result, timeout=300):
    """Read the summary JSON from an existing result bundle."""
    if not result.is_dir():
        raise EvidenceError(NO_BUNDLE)
    command = ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        raise EvidenceError("xcresulttool could not be run.") from None
    if completed.returncode != 0:
        raise EvidenceError(UNREADABLE_BUNDLE)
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


def number(text, name):
    if not NUMBER.fullmatch(text):
        raise EvidenceError(f"{name} must be a positive whole number without a leading zero.")
    return int(text)


def simulator(summary):
    """The one simulator that ran the tests. Configurations of one test plan may list it more than once."""
    configurations = summary.get("devicesAndConfigurations")
    found = set()
    for configuration in configurations if isinstance(configurations, list) else []:
        entry = configuration.get("device") if isinstance(configuration, dict) else None
        name = entry.get("deviceName") if isinstance(entry, dict) else None
        version = entry.get("osVersion") if isinstance(entry, dict) else None
        if not (isinstance(name, str) and name and isinstance(version, str) and version):
            raise EvidenceError("A device of the test summary has no name or OS version.")
        found.add((name, version))
    if len(found) != 1:
        raise EvidenceError(f"The test summary must name exactly one simulator, but names {len(found)}.")
    return found.pop()


def build(arguments, summary):
    run_id = number(arguments.run_id, "The run id")
    run_attempt = number(arguments.run_attempt, "The run attempt")
    commit, head = arguments.commit, arguments.checkout_head
    if not (SHA.fullmatch(commit) and SHA.fullmatch(head)):
        raise EvidenceError("The commit of the run and of the checkout must be full lowercase SHA-1 values.")
    if commit != head:
        raise EvidenceError(f"The checked-out commit {head} is not the commit of the run {commit}.")
    executed, passed, failed, skipped, expected_failures = summary_counts(summary)
    name, version = simulator(summary)
    return {
        "schema": 1, "job": arguments.job, "run_id": run_id, "run_attempt": run_attempt, "commit": commit,
        "simulator": {"name": name, "os": version},
        "executed": executed, "passed": passed, "failed": failed, "skipped": skipped,
        "expected_failures": expected_failures,
        "ok": passed > 0 and failed == 0,
    }


def failed_test_names(summary, limit=MAX_FAILED_NAMES):
    """The names of the failed tests in the summary, at most `limit` of them; an unreadable entry is left out."""
    names = []
    for failure in summary.get("testFailures") or []:
        name = failure.get("testIdentifierString") if isinstance(failure, dict) else None
        if isinstance(name, str) and name and name not in names:
            names.append(name.replace("\n", " "))
    if len(names) > limit:
        names = names[:limit] + [f"and {len(names) - limit} more"]
    return names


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
    parser = argparse.ArgumentParser()
    parser.add_argument("--job", required=True, choices=JOBS)
    parser.add_argument("--result", required=True, type=pathlib.Path)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--run-attempt", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--checkout-head", required=True)
    parser.add_argument("--out", required=True, type=pathlib.Path)
    arguments = parser.parse_args()
    arguments.out.unlink(missing_ok=True)
    try:
        summary = read_summary(arguments.result)
        evidence = build(arguments, summary)
    except EvidenceError as error:
        print(f"::error::{error} {NO_EVIDENCE} {arguments.job}.", file=sys.stderr)
        return 1
    arguments.out.parent.mkdir(parents=True, exist_ok=True)
    arguments.out.write_text(json.dumps(evidence, indent=2) + "\n")
    line = (f"UI tests of {evidence['job']} on {evidence['simulator']['name']} (OS {evidence['simulator']['os']}), "
            f"run {evidence['run_id']} attempt {evidence['run_attempt']}: executed {evidence['executed']}, "
            f"passed {evidence['passed']}, failed {evidence['failed']}, skipped {evidence['skipped']}, "
            f"expected failures {evidence['expected_failures']}")
    print(line)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as handle:
            handle.write(line + "\n\n")
    if evidence["executed"] == 0:
        print(f"::error::no UI test ran in {evidence['job']}: the result bundle holds no test.", file=sys.stderr)
    elif evidence["passed"] == 0:
        print(f"::error::no UI test passed in {evidence['job']}: every test was skipped, failed or an expected failure.",
              file=sys.stderr)
    if evidence["failed"]:
        noun = "UI test" if evidence["failed"] == 1 else "UI tests"
        print(f"::error::{evidence['failed']} {noun} failed in {evidence['job']}.", file=sys.stderr)
        names = failed_test_names(summary)
        if names:
            # self_hosted_runner.py reads this annotation in a re-run (FAILED_TESTS_PATTERN).
            print(f"::error::Failed UI tests in {evidence['job']}: {'; '.join(names)}", file=sys.stderr)
    return 0 if evidence["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
