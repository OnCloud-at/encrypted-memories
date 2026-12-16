#!/usr/bin/env python3
"""Report the slowest tests of a test log and compare the sum of all test durations with a stored baseline.

The log is the output of `swift test` or `xcodebuild test`. Two line formats carry a duration:
    Test Case '-[Suite test]' passed (1.234 seconds).            (XCTest)
    ✔ Test name passed after 1.234 seconds.                       (Swift Testing, also "with N test cases")
Suite lines and the "Test run with ..." line of Swift Testing add up the tests below them, so they are not counted.
An app diagnostic can split a Swift Testing function name across two consecutive log lines.

Usage:
    report_test_durations.py LOG --label NAME [--baseline FILE] [--top 10] [--check]
    report_test_durations.py LOG --label NAME --baseline FILE --update-baseline

The ten slowest tests go to stdout and to the file in GITHUB_STEP_SUMMARY.
--check fails (exit 1) when the sum grows by more than tolerance_percent over the baseline of NAME.
Without a baseline entry, or with a baseline of 0, --check passes and says so.
--update-baseline stores the sum of this log as the baseline of NAME. A maintainer runs it on the log of a green run.
Exit 2 means that the log has no test duration at all, so the format changed or the tests did not run.
"""
import argparse
import json
import os
import re
import sys

DEFAULT_TOLERANCE_PERCENT = 10
XCTEST = re.compile(r"Test Case '-\[(?P<name>.+?)\]' (?:passed|failed) \((?P<seconds>[0-9.]+) seconds\)")
SWIFT_TESTING = re.compile(
    r"[✔✘]\s+Test (?!run with )(?P<name>.+?) (?:with \d+ test cases? )?(?:passed|failed) after (?P<seconds>[0-9.]+) seconds")
SWIFT_INTERRUPTION = re.compile(
    r"(?P<start>[✔✘]\s+Test [\w`():]+?)"
    r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+[+-]\d{4} [\w.-]+\[\d+:\d+\] ")
SWIFT_FUNCTION_NAME = re.compile(r"[\w`]+\([\w:]*\)")
LOG_PREFIX = re.compile(r"^(?:[^\t]+\t[^\t]+\t)?\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z ")


def parse_durations(text):
    """Return [(test name, seconds)] in log order."""
    found = []
    pending = None
    for line in text.splitlines():
        match = XCTEST.search(line) or SWIFT_TESTING.search(line)
        if not match and pending:
            continuation = LOG_PREFIX.sub("", line).lstrip("\u200b")
            restored = SWIFT_TESTING.match(pending + continuation)
            if restored and SWIFT_FUNCTION_NAME.fullmatch(restored.group("name")):
                match = restored
        pending = None
        if match:
            found.append((match.group("name"), float(match.group("seconds"))))
        else:
            interrupted = SWIFT_INTERRUPTION.search(line)
            if interrupted:
                pending = interrupted.group("start")
    return found


def load_baseline(path):
    if not path or not os.path.exists(path):
        return {"version": 1, "tolerance_percent": DEFAULT_TOLERANCE_PERCENT, "logs": {}}
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict) or not isinstance(data.get("logs", {}), dict):
        raise SystemExit("The baseline file %s has no 'logs' object." % path)
    data.setdefault("version", 1)
    data.setdefault("tolerance_percent", DEFAULT_TOLERANCE_PERCENT)
    data.setdefault("logs", {})
    return data


def ratchet(label, total, baseline):
    """Return (ok, message). A missing or zero baseline passes."""
    entry = baseline["logs"].get(label) or {}
    seconds = entry.get("seconds")
    tolerance = baseline["tolerance_percent"]
    if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or seconds <= 0:
        return True, "No baseline for '%s': the ratchet passes. A maintainer sets it with --update-baseline." % label
    limit = seconds * (1 + tolerance / 100.0)
    change = (total - seconds) / seconds * 100.0
    detail = "sum %.1f s, baseline %.1f s (%+.1f percent), limit %.1f s (+%s percent)" % (
        total, seconds, change, limit, tolerance)
    if total > limit:
        return False, "The test durations of '%s' grew too much: %s. Remove tests or speed them up, or ask a " \
                      "maintainer to set a new baseline." % (label, detail)
    return True, "The test durations of '%s' stay within the limit: %s." % (label, detail)


def ui_observations(log):
    """Attribute only adjacent XCTest activities in a serial UI run. Never infer a pass from an idle wait."""
    activity = re.compile(r"^\s*t =\s*(\d+(?:\.\d+)?)s\s+(.+)$")
    case = re.compile(r"^Test Case '-\[([\w.]+ \w+)\]' (started|passed|failed|skipped)\b")
    current = idle = None
    failed, recovered, waits, alerts = set(), set(), {}, set()
    repeated = {}
    query = None
    start = last = count = 0
    for line in log.splitlines():
        line = LOG_PREFIX.sub("", line).lstrip("\u200b")
        event = case.match(line)
        if event:
            name, result = event.groups()
            current = name if result == "started" else None
            idle = None
            query = None
            if result == "failed":
                failed.add(name)
                recovered.discard(name)
            elif result == "passed" and name in failed:
                recovered.add(name)
            continue
        step = activity.match(line) if current else None
        if not step:
            continue
        seconds, action = float(step[1]), step[2]
        # A query may contain private text. Keep only the test name and the observed span for the report.
        if action.startswith(("Checking existence of ", "Get all elements bound by index for:")):
            if query != action or seconds < last:
                query, start, count = action, seconds, 0
            last = seconds
            count += 1
            if count >= 5 and seconds - start >= 30:
                repeated[current] = max(repeated.get(current, 0), seconds - start)
        elif not action.startswith(("Checking `Expect predicate ", "Capturing element debug description")):
            query = None
        if action.startswith("Failed to construct element query matching interruption. Interrupting element Alert"):
            # The diagnostic can contain private text. Keep only the test name and a known system category.
            kind = "Photos access" if "identifier: 'kTCCServicePhotos-staged-alert'" in action else "system alert"
            alerts.add((current, kind))
        if (idle is not None and seconds >= idle
                and action.startswith("App animations complete notification not received,")):
            waits.setdefault(current, []).append(seconds - idle)
        idle = seconds if action.startswith("Wait for ") and action.endswith(" to idle") else None
    return waits, sorted(recovered), sorted(alerts), repeated


def render(label, durations, top, ui=None):
    slowest = sorted(durations, key=lambda item: item[1], reverse=True)[:top]
    total = sum(seconds for _, seconds in durations)
    unit = "timed attempts" if ui is not None else "tests"
    counts = "%d %s, sum of durations %.1f s" % (len(durations), unit, total)
    lines = [counts]
    lines += ["%8.3f s  %s" % (seconds, name) for name, seconds in slowest]
    markdown = ["### Slowest tests: %s" % label, "", counts + ".", "",
                "| Seconds | Test |", "| ---: | --- |"]
    markdown += ["| %.3f | `%s` |" % (seconds, name.replace("|", "\\|")) for name, seconds in slowest]
    if ui is not None:
        waits, recovered, alerts, repeated = ui
        details = []
        if alerts:
            details.extend(["XCTest could not match an interrupting system alert during these tests.", ""])
            details.extend(f"- `{name}` ({kind})" for name, kind in alerts)
            details.append("")
        if waits:
            count = sum(map(len, waits.values()))
            elapsed = sum(map(sum, waits.values()))
            lines.append(f"::warning title=XCTest animation waits::{elapsed:.2f} s in {count} waits. "
                         "The job summary names the affected tests.")
            details.append(f"XCTest missed the animation notification in {count} measured idle wait"
                           f"{'s' if count != 1 else ''} ({elapsed:.2f} s total).")
            details.extend(f"- `{name}` ({sum(waits[name]):.2f} s)" for name in sorted(waits))
        if repeated:
            lines.append("::warning title=Repeated UI queries::At least five identical checks spanned 30 s or more. "
                         "The job summary names the affected tests.")
            details.extend(["", "Longest run of repeated queries per test (at least five checks over 30 s or more)", ""])
            details.extend(f"- `{name}` ({span:.2f} s)" for name, span in sorted(repeated.items()))
        if recovered:
            details.extend(["", "Passed after a failure", ""])
            details.extend(f"- `{name}`" for name in recovered)
            lines.append(f"::warning title=UI tests passed only on retry::See the job summary for the affected tests ({len(recovered)}).")
        lines.extend(details)
        markdown.extend(["", *details])
    return "\n".join(lines), "\n".join(markdown) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("log")
    parser.add_argument("--label", required=True)
    parser.add_argument("--ui", action="store_true", help="Report retries, alerts, repeated queries and idle waits for serial UI tests")
    parser.add_argument("--baseline")
    parser.add_argument("--top", type=int, default=10)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--update-baseline", action="store_true")
    args = parser.parse_args(argv)

    with open(args.log, encoding="utf-8", errors="replace") as handle:
        log = handle.read()
        durations = parse_durations(log)
    if not durations:
        print("The log %s has no test duration line. The log format changed, or no test ran." % args.log,
              file=sys.stderr)
        return 2
    total = sum(seconds for _, seconds in durations)

    text, markdown = render(args.label, durations, args.top, ui_observations(log) if args.ui else None)
    print(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(markdown)

    if args.update_baseline:
        if not args.baseline:
            parser.error("--update-baseline needs --baseline")
        baseline = load_baseline(args.baseline)
        baseline["logs"][args.label] = {"seconds": round(total, 1), "tests": len(durations)}
        with open(args.baseline, "w", encoding="utf-8") as handle:
            json.dump(baseline, handle, indent=2, sort_keys=True)
            handle.write("\n")
        print("Baseline of '%s' set to %.1f s over %d tests." % (args.label, total, len(durations)))
        return 0

    if args.check:
        ok, message = ratchet(args.label, total, load_baseline(args.baseline))
        print(message)
        if summary:
            with open(summary, "a", encoding="utf-8") as handle:
                handle.write(("%s\n" if ok else "**%s**\n") % message)
        if not ok:
            print("::warning title=Test duration ratchet::%s" % message)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
