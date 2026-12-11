#!/usr/bin/env python3
"""The retry of the hosted package tests: which failed XCTest cases may run once more, and what passed on a retry.

Usage:
  package_test_retry.py filter <log>
  package_test_retry.py report <label> <log> [<retry log>]

`swift test --repeat-until pass --maximum-repetitions 2` repeats a failed Swift Testing test, and only a Swift Testing
test. XCTest cases do not repeat. `filter` reads the log of such a run and prints one `swift test --filter` expression for
the XCTest cases that failed, and exits 0, only when the run holds nothing but failed XCTest cases:

  - at least one XCTest case failed, and at most MAX_CASES;
  - no Swift Testing test, suite or run failed in its last repetition;
  - every `error:` line of the log is the failure of one of those cases, so that a crash, a build error, an exit by signal
    or an error that a test printed is never hidden by a second run.

Otherwise it exits 1 and says why on stderr: the run fails as it did before. `report` prints the tests that passed on a
repetition (Swift Testing) or on the second run (XCTest), writes them to the job summary and, for the repeat-offender
report, to a warning annotation. It never changes a result.
"""
import os
import re
import sys

MAX_CASES = 20

FAILED_CASE = re.compile(r"^Test Case '-\[(?P<module>[^\s.\]]+(?:\.[^\s.\]]+)*)\.(?P<klass>[^\s.\]]+) (?P<method>[^\]\s]+)\]' failed \(")
PASSED_CASE = re.compile(r"^Test Case '-\[(?P<name>[^\]]+)\]' passed \(")
# The failure of an XCTest case: <file>:<line>: error: -[Module.Class method] : <message>
CASE_ERROR = re.compile(r": error: -\[[^\]]+\] : ")
# An error that ends a run in any other way: a tool error at the start of a line (`error: Exited with unexpected signal code
# 11`), a compiler diagnostic (`<file>.<ext>:<line>:<column>: error: `) and a runtime trap (`Fatal error: `). The word
# `error:` alone is no error: the source line that a compiler warning quotes (`func f(error: any Error)`), the messages of
# CoreData and the names of tests with an `error` argument contain it, and the log holds them next to a passing run.
ERROR_DIAGNOSTIC = re.compile(r"^(?:Fatal )?error: |\.\w+:\d+(?::\d+)?: error: |Fatal error: ")
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
# A Swift Testing test, suite or run that failed in its last repetition. "recorded an issue" lines also belong to
# repetitions that passed later, so only the final verdict lines count.
SWIFT_TESTING_FAILED = re.compile(r"^✘ (Test|Suite) .* failed after |^✘ Test run .* failed ")
REPETITION = re.compile(r"^◇ Test (?P<name>.+) started \(repetition 2\)\.?$")
SWIFT_TESTING_PASSED = "✔ Test {name} passed after "


def plain(line):
    """The line without the colour codes of the compiler."""
    return COLOUR.sub("", line)


def failed_cases(lines):
    found = []
    for line in lines:
        match = FAILED_CASE.match(line)
        if match:
            case = (f"{match.group('module')}.{match.group('klass')}", match.group("method"))
            if case not in found:
                found.append(case)
    return found


def retry_filter(text):
    """(filter, reason): the `swift test --filter` expression for the failed XCTest cases, or None and the reason."""
    lines = text.splitlines()
    cases = failed_cases(lines)
    if not cases:
        return None, "no XCTest case failed in this run"
    if len(cases) > MAX_CASES:
        return None, f"{len(cases)} XCTest cases failed; more than {MAX_CASES} points to a broken runner, not to flaky tests"
    if any(SWIFT_TESTING_FAILED.match(line) for line in lines):
        return None, "a Swift Testing test failed in its last repetition"
    unexplained = [line for line in map(plain, lines) if ERROR_DIAGNOSTIC.search(line) and not CASE_ERROR.search(line)]
    if unexplained:
        return None, f"an error that no failed XCTest case explains: {unexplained[0].strip()[:200]}"
    return "|".join("^" + re.escape(f"{klass}/{method}") + "$" for klass, method in cases), ""


def passed_on_repetition(text):
    """Names of the Swift Testing tests that started a second repetition and passed in it."""
    lines = text.splitlines()
    names = []
    for line in lines:
        match = REPETITION.match(line)
        if match and match.group("name") not in names:
            names.append(match.group("name"))
    return [name for name in names if any(line.startswith(SWIFT_TESTING_PASSED.format(name=name)) for line in lines)]


def passed_on_retry(text, cases):
    """Names of the retried XCTest cases that passed in the second run."""
    passed = {match.group("name") for match in map(PASSED_CASE.match, text.splitlines()) if match}
    return [f"{klass} {method}" for klass, method in cases if f"{klass} {method}" in passed]


def report(label, first_text, retry_text):
    names = [f"{name} (Swift Testing)" for name in passed_on_repetition(first_text)]
    if retry_text:
        names += [f"{name} (XCTest)" for name in passed_on_retry(retry_text, failed_cases(first_text.splitlines()))]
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


def main(argv):
    if len(argv) == 3 and argv[1] == "filter":
        expression, reason = retry_filter(read(argv[2]))
        if expression is None:
            print(f"[tests] not retried: {reason}", file=sys.stderr)
            return 1
        print(expression)
        return 0
    if len(argv) in (4, 5) and argv[1] == "report":
        retry_text = read(argv[4]) if len(argv) == 5 and os.path.exists(argv[4]) else ""
        report(argv[2], read(argv[3]), retry_text)
        return 0
    print(__doc__, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
