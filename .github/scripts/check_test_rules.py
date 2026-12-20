#!/usr/bin/env python3
"""Check the Swift test lines that a pull request adds against the test rules of CONTRIBUTING.md.

The check reads the diff BASE_SHA...HEAD_SHA and looks only at ADDED lines of Swift test files.
Lines that exist already are never flagged. A renamed file adds no line, and a line that the same diff
removes from a test file (a re-indented line, or a line that moves to another test file) is not new. It reports file,
line and rule, and it counts the added and removed test functions for the test budget.

A deliberate exception is a comment on the same line or alone on the line above:
    // test-rule-exception: <reason of at least 20 characters>
The check prints each exception that it honors.

Usage: check_test_rules.py [--base SHA] [--head SHA] [--labels '["a","b","c"]' --enforce-budget]
BASE_SHA and HEAD_SHA from the environment are the defaults of --base and --head.
Use --worktree at the root before a commit to check changes since HEAD, including new test files.
"""
import argparse
import bisect
import functools
import itertools
import json
import os
import pathlib
import re
import subprocess
import sys
from collections import Counter

BUDGET_LIMIT = 25
BUDGET_LABEL = "test-budget"
MIN_REASON_LENGTH = 20
LOOP_LIMIT = 1000
EXCEPTION = re.compile(r"//\s*test-rule-exception:(.*)$")

# Each rule has an id, the sentence that the report prints, and a pattern for the code part of a line.
# The code part has its comments and string literals removed, so a rule never matches text inside them.
RULES = (
    ("real-clock-elapsed", "Do not assert elapsed real time; advance a test clock.",
     re.compile(r"\b(ContinuousClock|SuspendingClock)\b|\bDate\s*\(\s*\)\s*\.\s*timeIntervalSince\s*\("
                r"|\bDate\s*\.\s*now\s*\.\s*timeIntervalSince\s*\(|\.timeIntervalSinceNow\b|\bDispatch(Wall)?Time\s*\.\s*now\b"
                r"|timeIntervalSince1970\s*-\s*[\w.()]*\.timeIntervalSince1970"
                r"|\bCFAbsoluteTimeGetCurrent\b|\bmach_absolute_time\b|\bsystemUptime\b")),
    ("polling-deadline", "Do not poll until a deadline on a real clock.",
     # A loop on an injected clock (while clock.now < deadline) is not matched: only a real clock in the condition is.
     re.compile(r"\bwhile\b[^{]*(\bDate\s*\(\s*\)|\bDate\s*\.\s*now\b|\bContinuousClock\b|\bSuspendingClock\b"
                r"|\bDispatch(Wall)?Time\b|\bsystemUptime\b)"
                r"|\b(let|var)\s+(deadline|timeout)\w*\s*=\s*(Date\s*\(\s*\)|Date\s*\.\s*now\b|ContinuousClock\b|SuspendingClock\b"
                r"|Dispatch(Wall)?Time\b)")),
    ("measure-block", "A measure block or performance metric is not a unit test.",
     re.compile(r"(?<![.\w])(self\s*\.\s*)?measure\s*(\{|\(\s*(metrics|options|block)\b)|\bmeasureMetrics\b"
                r"|\bXCT\w*Metric\b")),
    ("pixel-or-ocr", "Do not inspect pixels or recognize text in a test.",
     re.compile(r"\bVNRecognize\w*\b|\bVNRecognizedText\w*\b|\bCVPixelBuffer(Get|Lock)BaseAddress\b"
                r"|\bCFDataGetBytePtr\b|\.bitmapData\b|\bNSBitmapImageRep\b")),
)
LOOP_RULE = ("large-loop", "A test loops over more than %d items; test one case per decision." % LOOP_LIMIT)
NAME_RULE = ("slow-test-name", "A test named measure, performance or benchmark belongs in no test target.")

# An XCUITest drives a separate process and has no clock to inject: the element wait is its only way to
# synchronize. It stays allowed in a UI test target and is a violation in any other test target.
ELEMENT_WAIT = re.compile(r"\.\s*waitFor(?:Non)?Existence\s*\(")
# Match an XCTest expectation array or Dispatch time. A call to readiness.wait(for: id, ...) tests the product itself.
EXPECTATION_WAIT = re.compile(
    r"\bwaitForExpectations\s*\(|\bXCTWaiter\b|\bfulfillment\s*\(\s*of:|(?<!\w)(?<!func )wait\s*\(\s*for:\s*\["
    r"|\.\s*wait\s*\(\s*(wall)?[tT]imeout:\s*(\.now\s*\(|\.distantFuture|DispatchTime|DispatchWallTime)")

# These calls can wrap across lines. Do not match an injected clock's sleep(for:) or a single cooperative yield.
DELAY = re.compile(
    r"\b(?:Task(?:\s*<[\w.,\s]+>)?|(?:NS)?Thread)\s*\.\s*sleep\b"
    r"|(?<![.\w])sleep\s*\(\s*[0-9]|(?<![.\w])(?:usleep|nanosleep)\s*\("
    r"|(?<![.\w])(?<!await )(?<!func )sleep\s*\(\s*\w+\s*[.()]"
    r"|\b(?:Darwin|Glibc)\s*\.\s*(?:u|nano)?sleep\s*\("
    r"|\bRunLoop\s*\.\s*(?:current|main)\s*\.\s*run\s*\(\s*until\s*:"
    r"|\.\s*asyncAfter\s*\(\s*(?:deadline|wallDeadline)\s*:\s*\.now\(\)\s*\+"
    r"|\bTimer\s*\.\s*scheduledTimer\s*\("
)
EMPTY_YIELDS = re.compile(r"\bfor\s+_\s+in\s+\d[\d_]*\s*\.\.[.<]\s*\d[\d_]*\s*\{\s*await\s+Task\.yield\(\)\s*;?\s*\}")
ASSERTION = r"(?P<check>\bXCTAssert(?:True|False)?|#expect|#require)\s*\(\s*(?P<negated>!)?\s*"
# Match a named element, a field chain, a subscript or a simple row lookup. Leave compound conditions to review.
RECEIVER = r'\w+(?:\s*(?:\.\s*\w+|\[\s*(?:""|\w+)\s*\]|\(\s*(?:""|\w+)?\s*\)))*\s*\.\s*'
ARGUMENT = r"\s*\(\s*(?:timeout\s*:\s*(?P<limit>[\w.]+))?\s*\)"
UI_WAIT = RECEIVER + r"(?P<method>waitFor(?:(?:Hosted|Non)?Existence|HostedDisappearance))" + ARGUMENT
UI_ASSERTION = re.compile(ASSERTION + UI_WAIT + r"\s*(?=[,)])")
UI_COMPARISON = re.compile(r"\bXCTAssert(?P<not_equal>Not)?Equal\s*\(\s*" + UI_WAIT
                           + r"\s*,\s*(?P<expected>true|false)\s*(?=[,)])")
UI_REVERSED_COMPARISON = re.compile(r"\bXCTAssert(?P<not_equal>Not)?Equal\s*\(\s*(?P<expected>true|false)\s*,\s*"
                                    + UI_WAIT + r"\s*(?=[,)])")
UI_BINDING = re.compile(r"\blet\s+(?P<name>\w+)\s*=\s*" + UI_WAIT + r"\s+(?:try\s+)?"
                        + ASSERTION + r"(?P=name)\s*(?=[,)])")
UI_GUARD = re.compile(r"\bguard\s+" + UI_WAIT + r"\s*else\s*\{\s*XCTFail\s*\(")
UI_TIMEOUT = re.compile(r"\bXCTAssertEqual\s*\(\s*" + RECEIVER + r"(?P<method>waitUntilGone)" + ARGUMENT
                        + r"\s*,\s*\.timedOut\s*(?=[,)])")
UI_PATTERNS = (UI_ASSERTION, UI_COMPARISON, UI_REVERSED_COMPARISON, UI_BINDING, UI_GUARD, UI_TIMEOUT)

# Only a literal override on a required result is a violation. Negative checks often use a brief observation window.
APP_LIMIT = re.compile(r"@(?:Test|Suite)\s*\([^)]*?(?P<trait>\.timeLimit)\s*\(")
APP_POLL = (r"(?:try\s+)?await\s+(?P<poll>pollUntil|yieldUntil)\s*\(\s*timeout\s*:\s*"
            r"\.(?:seconds|milliseconds|microseconds|nanoseconds)\s*\(\s*[\d_.]+\s*\)"
            r"(?:\s*,[\w:().,\s]+)?\s*\)(?:\s*\{[^{}]*\})?")
POSITIVE_CHECK = r"(?:\bXCTAssert(?:True)?|#expect|#require)\s*\(\s*"
APP_ASSERTION = re.compile(POSITIVE_CHECK + APP_POLL + r"\s*(?=[,)])")
APP_BINDING = re.compile(r"\blet\s+(?P<name>\w+)\s*=\s*" + APP_POLL + r"\s+(?:try\s+)?"
                         + POSITIVE_CHECK + r"(?P=name)\s*(?=[,)])")
APP_GUARD = re.compile(r"\bguard\s+" + APP_POLL + r"\s*else\s*\{\s*XCTFail\s*\(")
APP_PATTERNS = (APP_LIMIT, APP_ASSERTION, APP_BINDING, APP_GUARD)


def ui_wait_rule(match):
    negative = match.re is UI_TIMEOUT
    if match.re in (UI_ASSERTION, UI_BINDING):
        negative = (match["check"] == "XCTAssertFalse") != bool(match["negated"])
    elif match.re in (UI_COMPARISON, UI_REVERSED_COMPARISON):
        negative = (match["expected"] == "false") != bool(match["not_equal"])
    limit = match["limit"]
    if negative:
        # A passing negative assertion spends the entire window. A 60-second control did so on every run.
        if (limit in (None, "hostedUIWaitLimit")
                or (re.fullmatch(r"\d[\d_]*(?:\.\d+)?", limit) and float(limit.replace("_", "")) >= 60)):
            return "long-absence-wait", "Check the outcome after an event, or use a short explicit absence window."
    elif match["method"] == "waitForNonExistence":
        return "hosted-state-wait", "Use waitForHostedDisappearance() after dismissing a required UI element."
    elif (match["method"] == "waitForExistence" or
          (match["method"] == "waitForHostedExistence" and
           limit not in (None, "hostedUIWaitLimit", "XCUIApplication.dialogWaitTimeout"))):
        return "hosted-state-wait", "Use waitForHostedExistence() for required UI elements. It checks immediately."
    return None


def wait_findings(path, codes, unchanged):
    """Use context to find wrapped calls. Only report lines that the change adds."""
    findings = {}
    patterns = [DELAY, EMPTY_YIELDS, EXPECTATION_WAIT]
    if not is_ui_test_file(path):
        patterns.append(ELEMENT_WAIT)
    if path.startswith("iOSUITests/"):
        patterns.extend(UI_PATTERNS)
    if path.startswith("iOSTests/"):
        patterns.extend(APP_PATTERNS)
    # A diff hunk can include context lines. Do not join calls across a gap in the diff.
    for _, group in itertools.groupby(enumerate(codes), key=lambda entry: entry[1] - entry[0]):
        numbers = [number for _, number in group]
        text = "\n".join(codes[n] for n in numbers)
        breaks = [i for i, char in enumerate(text) if char == "\n"]
        for pattern in patterns:
            for match in pattern.finditer(text):
                offset = match.start()
                if pattern in UI_PATTERNS:
                    rule = ui_wait_rule(match)
                    offset = match.start("method")
                elif pattern in APP_PATTERNS:
                    rule = "hosted-state-wait", "Use .hostedTimeLimit and the default pollUntil or yieldUntil timeout."
                    offset = match.start("trait" if pattern is APP_LIMIT else "poll")
                elif pattern is EMPTY_YIELDS:
                    rule = "fixed-yields", "Signal readiness instead of yielding a fixed number of times."
                elif pattern in (ELEMENT_WAIT, EXPECTATION_WAIT):
                    rule = "wait-with-timeout", "Wait for a signal from the operation or inject a test clock."
                else:
                    rule = "real-clock-sleep", "Inject a test clock or wait for an observable result."
                number = numbers[bisect.bisect_left(breaks, offset)]
                if number in unchanged:
                    first = bisect.bisect_left(breaks, match.start())
                    last = bisect.bisect_left(breaks, match.end() - 1)
                    number = next((n for n in numbers[first:last + 1] if n not in unchanged and codes[n].strip()), None)
                if rule and number is not None:
                    findings.setdefault(number, {})[rule[0]] = rule[1]
    return findings

# A UI test finds an element by its accessibility identifier when the app gives one. The visible text is a localized copy
# that breaks when the copy or the language changes. The app gives the same element an identifier next to the
# accessibility label that carries the text, and the catalog holds the text in every language.
UI_TEXT_RULE = ("copied-ui-text", "Find this element by its accessibility identifier (%s), not by its visible text.")
UI_TEXT_QUERY = re.compile(r'\.(buttons|staticTexts|switches|navigationBars|otherElements|textFields|secureTextFields'
                           r'|alerts|images|sheets|cells)\["((?:[^"\\]|\\.)*)"\]')
APP_IDENTIFIER = re.compile(r'\.accessibilityIdentifier\("([A-Za-z0-9_.]+)"\)')
APP_LABEL_KEY = re.compile(r'\.accessibilityLabel\(\s*String\(localized: "([A-Za-z0-9_.]+)"')
REPOSITORY = pathlib.Path(__file__).resolve().parents[2]
UPGRADE_TEST_DIRECTORY = "scripts/upgrade-test/"  # drives published releases, which may lack a newer identifier


@functools.lru_cache(maxsize=None)
def identifiers_by_text(root=REPOSITORY):
    """{visible text: identifier} of every element whose accessibility label and identifier the app sets together."""
    catalog = json.loads((root / "iOSApp" / "Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    sources = [*(root / "iOSApp").rglob("*.swift"), *(root / "Packages" / "EncryptedMemoriesKit" / "Sources").rglob("*.swift")]
    found = {}
    for source in sources:
        lines = source.read_text(encoding="utf-8", errors="replace").splitlines()
        for number, line in enumerate(lines):
            identifier = APP_IDENTIFIER.search(line)
            if not identifier:
                continue
            for neighbor in lines[max(0, number - 3): number + 4]:
                for key in APP_LABEL_KEY.findall(neighbor):
                    for localization in catalog.get(key, {}).get("localizations", {}).values():
                        text = localization.get("stringUnit", {}).get("value")
                        if text:
                            found[text] = identifier.group(1)
    return found


INTEGER = r"(-?[0-9][0-9_]*)"
# Match a complete range in a loop or collection expression. An operator or member access can make either endpoint computed.
LITERAL_RANGE = re.compile(r"(?:^|\bin\b|[([{,]|(?<![=!<>])=(?!=))\s*" + INTEGER
                           + r"\s*\.\.([.<])\s*" + INTEGER + r"(?=\s*(?:$|[)\]{},]|\bwhere\b))")
LITERAL_STRIDE = re.compile(r"\bstride\s*\(\s*from:\s*" + INTEGER + r"\s*,\s*(to|through):\s*"
                            + INTEGER + r"\s*,\s*by:\s*" + INTEGER + r"\s*\)")
REPEAT_COUNT = re.compile(r"(?:\bArray|\[[^\]]*\])\s*\(\s*repeating:[^)]*\bcount:\s*([0-9][0-9_]*)\b")
LOOP_CONTEXT = re.compile(r"\b(for|map|forEach|compactMap|flatMap|reduce|filter|allSatisfy|contains|stride|Array|Set)\b")
STRING_OPEN = re.compile(r'(?P<hashes>#+)?(?P<quotes>"""|")')
TEST_ATTRIBUTE = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*?@Test\b")
FUNCTION = re.compile(r"\bfunc\s+(`[^`]+`|\w+)\s*[(<]")
XCTEST_FUNCTION = re.compile(
    r"^\s*(?:(?:@\w+(?:\([^)]*\))?|override|public|internal|final)\s+)*"
    r"func\s+(test\w*)\s*\(\s*\)\s*(?:(?:async|throws)\b\s*)*"
    r"(?:->\s*(?:(?:Swift\.)?Void|\(\s*\))\s*)?(?=\{|$)"
)
DISPLAY_NAME = re.compile(r'@Test\s*\(\s*"((?:[^"\\]|\\.)*)"')
SLOW_NAME = re.compile(r"^(test)?(measure|performance|benchmark)", re.IGNORECASE)
LOOKAHEAD = 3


def is_swift_test_file(path):
    """A Swift file below a directory named Tests, TestSupport or ending in Tests (iOSTests, iOSUITests, ...)."""
    if not path.endswith(".swift"):
        return False
    return any(part in ("Tests", "TestSupport") or part.endswith("Tests") for part in path.split("/")[:-1])


def is_ui_test_file(path):
    return any(part.endswith("UITests") for part in path.split("/")[:-1])


def code_lines(lines, comments=None):
    """Return {line number: code} for added lines, without comments of both kinds and without string literals.

    Reset the state between hunks. The diff omits the intervening lines.
    """
    result = {}
    depth = 0
    string_end = string_escape = None
    previous = None
    for number in sorted(lines):
        if previous is not None and number != previous + 1:
            depth = 0
            string_end = string_escape = None
        previous = number
        text = lines[number]
        code = []
        index = 0
        while index < len(text):
            if string_end:
                if text.startswith(string_escape, index):
                    index += len(string_escape) + 1
                elif text.startswith(string_end, index):
                    index += len(string_end)
                    string_end = string_escape = None
                else:
                    index += 1
            elif text.startswith("/*", index):
                depth += 1
                index += 2
            elif depth:
                if text.startswith("*/", index):
                    depth -= 1
                    index += 2
                else:
                    index += 1
            elif text.startswith("//", index):
                if comments is not None:
                    comments[number] = text[index:]
                break
            elif literal := STRING_OPEN.match(text, index):
                hashes = literal["hashes"] or ""
                string_end = literal["quotes"] + hashes
                string_escape = "\\" + hashes
                code.append('""')
                index = literal.end()
            else:
                code.append(text[index])
                index += 1
        result[number] = "".join(code)
    return result


def parse_diff(text, context=None, old_context=None):
    """Keep context separate. It can identify a wrapped call, but can never count as a new violation or test."""
    files = {}
    old_path = new_path = None
    old_no = new_no = old_left = new_left = 0
    for raw in text.splitlines():
        if old_left or new_left:
            if raw.startswith("+"):
                files[new_path][0][new_no] = raw[1:]
                new_no += 1
                new_left -= 1
            elif raw.startswith("-"):
                files[old_path][1][old_no] = raw[1:]
                old_no += 1
                old_left -= 1
            elif raw.startswith(" "):
                if context is not None:
                    context.setdefault(new_path, {})[new_no] = raw[1:]
                if old_context is not None:
                    old_context.setdefault(old_path, {})[old_no] = raw[1:]
                old_no += 1
                new_no += 1
                old_left -= 1
                new_left -= 1
            continue
        if raw.startswith("--- "):
            old_path = raw[6:].rstrip("\t") if raw.startswith("--- a/") else None
        elif raw.startswith("+++ "):
            new_path = raw[6:].rstrip("\t") if raw.startswith("+++ b/") else None
            for path in (old_path, new_path):
                if path is not None:
                    files.setdefault(path, ({}, {}))
        elif raw.startswith("@@"):
            match = re.match(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", raw)
            if match and (old_path is not None or new_path is not None):
                old_no, new_no = int(match.group(1)), int(match.group(3))
                old_left = int(match.group(2) if match.group(2) is not None else 1)
                new_left = int(match.group(4) if match.group(4) is not None else 1)
    return files


def test_declarations(lines, context=None):
    """Return [(line number, name, display name)] for the test functions that these lines declare.

    A Swift Testing test is an @Test attribute and the function that follows it. An XCTest test is a function whose
    name starts with test and that takes no arguments and returns no value. A function right after an
    @Test line is counted once, with its attribute.
    """
    found = []
    attributed = set()
    codes = code_lines({**(context or {}), **lines})
    for number in sorted(lines):
        if not TEST_ATTRIBUTE.match(codes[number]):
            continue
        name = None
        for ahead in range(0, LOOKAHEAD + 1):
            line = lines.get(number + ahead)
            if line is None:
                break
            function = FUNCTION.search(codes[number + ahead])
            if function:
                name = function.group(1).strip("`")
                attributed.add(number + ahead)
                break
        display = DISPLAY_NAME.search(lines[number])
        found.append((number, name or (display.group(1) if display else "line %d" % number),
                      display.group(1) if display else None))
    for number in sorted(lines):
        if number in attributed:
            continue
        function = XCTEST_FUNCTION.match(codes[number])
        if function:
            found.append((number, function.group(1), None))
    return sorted(found)


def exception_reason(lines, number, comments):
    """Return (reason, valid) of the marker on this line or alone on the line above, or None without a marker."""
    for candidate, comment_only in ((number, False), (number - 1, True)):
        line = lines.get(candidate)
        if line is None:
            continue
        match = EXCEPTION.match(comments.get(candidate, ""))
        if not match:
            continue
        if comment_only and not line.strip().startswith("//"):
            continue
        reason = match.group(1).strip()
        return reason, len(reason) >= MIN_REASON_LENGTH
    return None


def loop_size(code):
    """The largest iteration count that literal values determine on this line, or 0."""
    counts = [int(count.replace("_", "")) for count in REPEAT_COUNT.findall(code)]
    if LOOP_CONTEXT.search(code):
        for start, bound, end in LITERAL_RANGE.findall(code):
            distance = int(end.replace("_", "")) - int(start.replace("_", ""))
            counts.append(distance + (bound == "."))
        for start, bound, end, step in LITERAL_STRIDE.findall(code):
            step = int(step.replace("_", ""))
            if step == 0:
                continue
            distance = int(end.replace("_", "")) - int(start.replace("_", ""))
            distance = distance if step > 0 else -distance
            counts.append((distance + (bound == "through") + abs(step) - 1) // abs(step))
    return max([0, *counts])


def removed_pool(files):
    """Count removed lines across all Swift test files, ignoring whitespace at the ends."""
    return Counter(text.strip() for path, (_, removed) in files.items() if is_swift_test_file(path)
                   for text in removed.values() if text.strip())


def moved_lines(added, pool):
    """Line numbers of added lines that the same diff removes somewhere, except for leading space.

    A re-indented line, a line that moves inside a file, and a line that moves to another file are not new lines.
    Each removed line excuses one added line only (the pool counts them down), so a copy of an old line (one
    removal, two additions) still counts as new.
    """
    moved = set()
    for number in sorted(added):
        text = added[number].strip()
        if text and pool[text] > 0:
            pool[text] -= 1
            moved.add(number)
    return moved


def check_added_lines(path, lines, pool=None, context=None):
    """Return (violations, exceptions) of one test file. Each is a list of tuples that start with path and line."""
    violations, exceptions = [], []
    declared = {number: (name, display) for number, name, display in test_declarations(lines, context)}
    moved = moved_lines(lines, pool if pool is not None else Counter())
    comments = {}
    context = context or {}
    codes = code_lines({**context, **lines}, comments)
    waits = wait_findings(path, codes, moved | context.keys())
    for number in sorted(lines):
        code = codes[number]
        if code.strip() == "" or number in moved:
            continue
        hits = list(waits.get(number, {}).items())
        for rule_id, message, pattern in RULES:
            match = pattern.search(code)
            if match:
                hits.append((rule_id, message))
        if is_ui_test_file(path) and not path.startswith(UPGRADE_TEST_DIRECTORY):
            for _, text in UI_TEXT_QUERY.findall(lines[number]):
                if text in identifiers_by_text():
                    hits.append((UI_TEXT_RULE[0], UI_TEXT_RULE[1] % identifiers_by_text()[text]))
        size = loop_size(code)
        if size > LOOP_LIMIT:
            hits.append((LOOP_RULE[0], LOOP_RULE[1] + " (%d)" % size))
        if number in declared:
            name, display = declared[number]
            if SLOW_NAME.match(name) or (display and SLOW_NAME.match(display)):
                hits.append(NAME_RULE)
        for rule_id, message in hits:
            marker = exception_reason(lines, number, comments)
            if marker and marker[1]:
                exceptions.append((path, number, rule_id, marker[0]))
            elif marker:
                violations.append((path, number, rule_id,
                                   "%s The exception reason needs %d characters." % (message, MIN_REASON_LENGTH),
                                   lines[number].strip()))
            else:
                violations.append((path, number, rule_id, message, lines[number].strip()))
    return violations, exceptions


def git_diff(base, head, *, worktree=False):
    # A block comment can start before a small diff hunk and enclose newly added declarations.
    command = ["git", "--no-optional-locks", "-c", "core.quotePath=false", "diff", "--unified=1000000", "--no-color", "--no-ext-diff", "-M"]
    if worktree:
        command += ["HEAD", "--", "*.swift"]
    elif base and subprocess.run(["git", "cat-file", "-e", base + "^{commit}"], capture_output=True).returncode == 0:
        command += [base + "..." + head, "--", "*.swift"]
    else:
        # No usable base (first push, a manual run): the last commit alone, like the whitespace check.
        command = ["git", "-c", "core.quotePath=false", "diff-tree", "-p", "--root", "-m", "--first-parent",
                   "--unified=1000000", "--no-color", "--no-ext-diff", "-M", head, "--", "*.swift"]
    result = subprocess.run(command, capture_output=True, text=True, errors="replace")
    if result.returncode != 0:
        raise SystemExit("git diff failed: " + result.stderr.strip())
    return result.stdout


def add_untracked_tests(files):
    """Include new Swift tests without staging any file. The ordinary Git diff has no untracked files."""
    names = subprocess.check_output(["git", "ls-files", "-z", "--others", "--exclude-standard", "--", "*.swift"])
    for path in os.fsdecode(names).split("\0"):
        if not is_swift_test_file(path):
            continue
        file = pathlib.Path(path)
        if file.is_symlink() or not file.is_file():
            raise SystemExit(f"Cannot check {path}. Expected a regular Swift test file.")
        removed = files.get(path, ({}, {}))[1]
        files[path] = (dict(enumerate(file.read_text(encoding="utf-8").splitlines(), 1)), removed)


def count_tests(files, context, old_context):
    """Return (added, removed): test functions by name, with a name that appears on both sides cancelled out."""
    added, removed = Counter(), Counter()
    for path, (plus, minus) in files.items():
        if not is_swift_test_file(path):
            continue
        added.update(name for _, name, _ in test_declarations(plus, context.get(path)))
        removed.update(name for _, name, _ in test_declarations(minus, old_context.get(path)))
    return sum((added - removed).values()), sum((removed - added).values())


def budget_problem(added, labels, enforce):
    if not enforce or added <= BUDGET_LIMIT:
        return None
    if BUDGET_LABEL in labels:
        return None
    return ("The pull request adds %d tests, more than %d. Ask a maintainer for the label %s, and say why in the "
            "pull request text." % (added, BUDGET_LIMIT, BUDGET_LABEL))


def write_summary(violations, exceptions, added, removed, problem):
    target = os.environ.get("GITHUB_STEP_SUMMARY")
    if not target:
        return
    rows = ["### Test rules", "", "Tests added: %d, removed: %d." % (added, removed), ""]
    if problem:
        rows += ["**" + problem + "**", ""]
    for path, number, rule, message, code in violations:
        rows.append("- `%s:%d` `%s`: %s" % (path, number, rule, message))
    for path, number, rule, reason in exceptions:
        rows.append("- Exception `%s:%d` `%s`: %s" % (path, number, rule, reason))
    if not violations and not exceptions:
        rows.append("No added test line breaks a rule.")
    with open(target, "a", encoding="utf-8") as handle:
        handle.write("\n".join(rows) + "\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--base", default=os.environ.get("BASE_SHA", ""))
    parser.add_argument("--head", default=os.environ.get("HEAD_SHA", "HEAD") or "HEAD")
    parser.add_argument("--labels", default="[]", help="A JSON array of pull request label names.")
    parser.add_argument("--enforce-budget", action="store_true",
                        help="Fail when more than %d tests are added without the label %s." % (BUDGET_LIMIT, BUDGET_LABEL))
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--diff-file", help="Read this unified diff instead of running git (for tests).")
    source.add_argument("--worktree", action="store_true", help="Check all local changes since HEAD from the repository root.")
    args = parser.parse_args(argv)

    try:
        labels = json.loads(args.labels)
        if not isinstance(labels, list) or not all(isinstance(label, str) for label in labels):
            raise ValueError
    except ValueError:
        parser.error("--labels must be a JSON array of strings.")

    if args.diff_file:
        with open(args.diff_file, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    else:
        if args.worktree and subprocess.check_output(["git", "rev-parse", "--show-prefix"]).strip():
            parser.error("Run --worktree from the repository root.")
        text = git_diff(args.base, args.head, worktree=args.worktree)
    context, old_context = {}, {}
    files = parse_diff(text, context, old_context)
    if args.worktree:
        add_untracked_tests(files)

    violations, exceptions = [], []
    pool = removed_pool(files)
    for path in sorted(files):
        if is_swift_test_file(path):
            found, excused = check_added_lines(path, files[path][0], pool, context.get(path))
            violations += found
            exceptions += excused
    added, removed = count_tests(files, context, old_context)
    problem = budget_problem(added, labels, args.enforce_budget)

    for path, number, rule, message, code in violations:
        print("%s:%d: [%s] %s\n    %s" % (path, number, rule, message, code[:160]))
    for path, number, rule, reason in exceptions:
        print("%s:%d: [%s] allowed by exception: %s" % (path, number, rule, reason))
    print("Tests added: %d, removed: %d (budget %d%s)." % (
        added, removed, BUDGET_LIMIT, "" if args.enforce_budget else ", not enforced for this event"))
    if problem:
        print(problem)
    write_summary(violations, exceptions, added, removed, problem)
    if violations:
        print("%d line(s) break the test rules (CONTRIBUTING.md, Tests). Fix them, or add "
              "'// test-rule-exception: <reason of at least %d characters>'." % (len(violations), MIN_REASON_LENGTH))
    return 1 if violations or problem else 0


if __name__ == "__main__":
    sys.exit(main())
