#!/usr/bin/env python3
"""Select the hosted package tests that can run once more. Verify and report the retry.

Usage:
  package_test_retry.py filter <log>
  package_test_retry.py verify <log> <retry log>
  package_test_retry.py report <label> <log> [<retry log>]

SwiftPM can return 1 after a passing in-process repetition, or 0 when a filter selects nothing.
Use one independent retry for both frameworks. Pair each log with its Swift Testing events at <log>.jsonl.
Never use an argument value or a display name as a test ID. Keep argument details out of the report.
"""
from collections import Counter
import json
import os
import re
import sys

MAX_CASES = 20

# XCTest can mix a ResourcePermit diagnostic with a complete case record on the same line.
RESOURCE_PERMIT = r"\[ResourcePermit\] action=(?:acquire|release) [^'\r\n]*?"
QUALIFIED_CLASS = r"[\w-]+(?:\.[\w-]+)*"
CASE_ID = rf"Test Case '-\[(?P<klass>{QUALIFIED_CLASS}) (?P<method>[\w-]+)\]' "
CASE_EVENT = re.compile(CASE_ID + r"(?:(?P<start>started)\.|(?P<result>passed|failed|skipped) \([0-9.]+ seconds\)\.)"
                        + rf"(?:\s*{RESOURCE_PERMIT})?$")
PARALLEL_EVENT = re.compile(rf"Test case '(?P<klass>{QUALIFIED_CLASS})\.(?P<method>[\w-]+)\(\)' "
                            r"(?P<result>started|passed|failed|skipped) on '(?P<worker>[^']+)'"
                            r"(?: \([0-9.]+ seconds\))?$")
CASE_PREFIX = re.compile(rf"^(?:{RESOURCE_PERMIT})?(?=Test [Cc]ase\b)")
# The failure of an XCTest case: <file>:<line>: error: -[Module.Class method] : <message>
CASE_ERROR = re.compile(r": error: -\[(?P<name>[^\]]+)\] : ")
# An error that ends a run in any other way: a tool error at the start of a line (`error: Exited with unexpected signal code
# 11`), a compiler diagnostic (`<file>.<ext>:<line>:<column>: error: `) and a runtime trap (`Fatal error: `). The word
# `error:` alone is no error: the source line that a compiler warning quotes (`func f(error: any Error)`), the messages of
# CoreData and the names of tests with an `error` argument contain it, and the log holds them next to a passing run.
ERROR_DIAGNOSTIC = re.compile(r"^error: |\.\w+:\d+(?::\d+)?: error: |Fatal error: |error: Exited with unexpected signal")
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
# A Swift Testing test, suite or run that failed in its last repetition. "recorded an issue" lines also belong to
# repetitions that passed later, so only the final verdict lines count.
SWIFT_TESTING_FAILED = re.compile(r"✘ (Test|Suite) .* failed after |✘ Test run .* failed ")
SWIFT_TESTING_PASSED_RUN = re.compile(r"[✔━] Test run with (\d+) tests?\b.*? passed after ")
FAILED_TARGET = re.compile(r"^  - (\S+) \((Swift Testing|XCTest)\)$", re.MULTILINE)
REPETITION = re.compile(r"^◇ Test (?:case passing .+ to )?(?P<name>.+) started \(repetition 2\)\.?$")
SWIFT_TESTING_PASSED = re.compile(r"^[✔━] Test (?P<name>.+?)(?: with \d+ test cases?)? passed after ")


def plain(line):
    """The line without the colour codes of the compiler."""
    return COLOUR.sub("", line)


def xctest_event(line):
    """Read one bounded case event. A diagnostic that quotes a verdict cannot provide one."""
    line = plain(line)
    prefix = CASE_PREFIX.match(line)
    if prefix is None:
        return None
    record = line[prefix.end():]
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
        # Parallel XCTest may print a serial start, followed by its per-device verdict. The serial start has no
        # device identity, so it can be paired only when the class and method identify a single active case.
        compatible = [start for start in opened if start[:2] == case[:2] and start[2] is None]
        if case[2] is None or len(compatible) != 1:
            raise ValueError("an XCTest result has no preceding start")
        opened.remove(compatible[0])
    else:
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


def failed_cases(text):
    return [case for case, results in case_results(text).items() if "failed" in results]


def swift_results(path, *, retry=False):
    """Return failed and executed Swift Testing functions with the argument rows of each function."""
    functions, executed, failures = {}, {}, set()
    opened, rows = set(), Counter()
    runs = 0
    active = False
    with open(path + ".jsonl", encoding="utf-8") as events:
        for line in events:
            record = json.loads(line)
            data = record["payload"]
            kind = data["kind"]
            if record["version"] != "6.4.0":
                raise ValueError("unexpected event stream version")
            if record["kind"] == "test":
                if kind == "function":
                    if not isinstance(data["isParameterized"], bool):
                        raise ValueError("invalid test declaration")
                    functions[data["id"]] = data["isParameterized"]
                continue
            if record["kind"] != "event":
                raise ValueError("unknown record")
            test = data.get("testID")
            if kind == "runStarted" and not active:
                active, failed = True, False
                continue
            if not active or kind == "runStarted":
                raise ValueError("incomplete test run")
            if kind == "testSkipped" and retry:
                raise ValueError("skipped test in retry")
            if kind == "testStarted":
                if test in opened or test in executed:
                    raise ValueError("duplicate test")
                opened.add(test)
                if test in functions:
                    executed[test] = Counter()
            elif kind == "testEnded":
                opened.remove(test)
            elif kind == "testCaseStarted":
                if test not in opened or not functions[test]:
                    raise ValueError("unexpected argument row")
                # The 6.4 stream identifies the row in its start message. Compare the multiset in memory.
                label = data["messages"][0]["text"]
                if not isinstance(label, str) or not label.strip():
                    raise ValueError("unidentified argument row")
                executed[test][label] += 1
                rows[test] += 1
            elif kind == "testCaseEnded":
                if rows[test] < 1:
                    raise ValueError("missing argument row")
                rows[test] -= 1
            elif kind == "issueRecorded" and data["issue"]["isFailure"]:
                if test not in opened or test not in functions:
                    raise ValueError("unattributed failure")
                failures.add(test)
                failed = True
            elif kind == "runEnded":
                verdict = data["messages"][0]["symbol"]
                if opened or any(rows.values()) or verdict not in ({"fail"} if failed else {"pass", "passWithKnownIssue"}):
                    raise ValueError("unexplained test verdict")
                runs += 1
                active = False
    if not runs or active or any(functions[test] and not executed[test] for test in failures):
        raise ValueError("incomplete test results")
    return {test: executed[test] for test in sorted(failures)}, executed


def blocking_error(text, cases, swift=()):
    """Only diagnostics for the selected tests can accompany a retry."""
    log = plain(text)
    targets = {(klass.split(".")[0], "XCTest") for klass, _ in cases}
    targets.update((test.split(".")[0], "Swift Testing") for test in swift)
    failed_targets = set(FAILED_TARGET.findall(log))
    if swift or failed_targets or "Some test targets reported failures:" in log:
        if not targets or failed_targets != targets:
            return "the failed SwiftPM targets do not match the failed tests"
    if not swift and SWIFT_TESTING_FAILED.search(log):
        return "a Swift Testing failure has no matching event"
    if len(re.findall(r"✘ Test (?!run with ).*? failed after ", log)) != len(swift):
        return "the Swift Testing failures do not match the log"
    failed_runs = log.count("✘ Test run with ")
    if failed_runs != len({test.split(".")[0] for test in swift}):
        return "the failed Swift Testing runs do not match the failed targets"
    if log.count("◇ Test run started") != len(SWIFT_TESTING_PASSED_RUN.findall(log)) + failed_runs:
        return "incomplete Swift Testing run"
    names = {f"{klass} {method}" for klass, method in cases}
    for line in log.splitlines():
        if "error:" not in line:
            continue
        # Concurrent output can put two diagnostics on one line. Ignore only the known case headers.
        if (any(error["name"] not in names for error in CASE_ERROR.finditer(line))
                or ERROR_DIAGNOSTIC.search(CASE_ERROR.sub("", line))):
            return f"an error that no failed XCTest case explains: {line.strip()[:200]}"
    return ""


def retry_filter(text, swift=None):
    """Select complete IDs. Swift Testing matches the source suffix too."""
    cases = failed_cases(text)
    swift = swift or {}
    count = len(cases) + sum(max(1, sum(rows.values())) for rows in swift.values())
    if not count:
        return None, "no failed case identified"
    if count > MAX_CASES:
        return None, f"a retry of {count} cases exceeds {MAX_CASES} and can indicate a broken runner"
    reason = blocking_error(text, cases, swift)
    if reason:
        return None, reason
    try:
        case_results(text, require_complete=True)
    except ValueError as error:
        return None, str(error)
    names = [f"{klass}/{method}" for klass, method in cases] + list(swift)
    return "|".join("^" + re.escape(name) + "$" for name in names), ""


def passed_on_repetition(text):
    """Keep archived logs with in-process repetitions readable. Never report argument values."""
    repeated, passed = set(), []
    for line in plain(text).splitlines():
        if start := REPETITION.match(line):
            repeated.add(start["name"])
        elif repeated and (end := SWIFT_TESTING_PASSED.match(line)) and end["name"] in repeated:
            passed.append(end["name"])
            repeated.remove(end["name"])
    return passed


def passed_on_retry(text, cases):
    """Names of the retried XCTest cases that passed in the second run."""
    results = case_results(text)
    return [f"{klass} {method}" for klass, method in cases if results.get((klass, method)) == ["passed"]]


def report(label, first_text, retry_text, recovered=()):
    names = [f"{name} (Swift Testing)" for name in passed_on_repetition(first_text)]
    names.extend(f"{test.rsplit('/', 1)[0]} (Swift Testing)" for test in recovered)
    if retry_text:
        names += [f"{name} (XCTest)" for name in passed_on_retry(retry_text, failed_cases(first_text))]
    if not names:
        print(f"[tests] {label}: no test passed only on a retry.")
        return
    lines = [f"Package tests of {label} that passed on their retry:"] + [f"- {name}" for name in names]
    print("\n".join(lines))
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write("\n".join(lines) + "\n\n")
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::warning title=Tests of {label} passed only on a retry::" + ", ".join(names))


def read(path):
    with open(path, errors="replace") as handle:
        return handle.read()


def command(argv):
    if len(argv) == 4 and argv[1] == "verify":
        first = read(argv[2])
        expected = {case: ["passed"] for case in failed_cases(first)}
        selected, _ = swift_results(argv[2])
        failed, actual = swift_results(argv[3], retry=True)
        retry = read(argv[3])
        reported = sum(map(int, SWIFT_TESTING_PASSED_RUN.findall(plain(retry))))
        try:
            actual_xctest = case_results(retry, require_complete=True)
        except ValueError as error:
            print(f"[tests] invalid XCTest retry: {error}", file=sys.stderr)
            return 1
        if (not retry_filter(first, selected)[0] or failed or actual != selected
                or reported != len(selected) or actual_xctest != expected or blocking_error(retry, ())):
            print("[tests] the retry must pass each selected test exactly once with the same arguments", file=sys.stderr)
            return 1
        return 0
    if len(argv) == 3 and argv[1] == "filter":
        selected, _ = swift_results(argv[2])
        expression, reason = retry_filter(read(argv[2]), selected)
        if expression is None:
            print(f"[tests] not retried: {reason}", file=sys.stderr)
            return 1
        print(expression)
        return 0
    if len(argv) in (4, 5) and argv[1] == "report":
        retry_text = read(argv[4]) if len(argv) == 5 and os.path.exists(argv[4]) else ""
        recovered = []
        if retry_text and os.path.exists(argv[3] + ".jsonl"):
            selected, _ = swift_results(argv[3])
            failed, actual = swift_results(argv[4], retry=True)
            recovered = [test for test in selected if test not in failed and actual.get(test) == selected[test]]
        report(argv[2], read(argv[3]), retry_text, recovered)
        return 0
    print(__doc__, file=sys.stderr)
    return 64


def main(argv):
    try:
        return command(argv)
    except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError):
        print("[tests] not retried: missing or inconsistent Swift Testing evidence", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
