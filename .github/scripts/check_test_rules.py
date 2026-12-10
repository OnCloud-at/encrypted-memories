#!/usr/bin/env python3
"""Check the Swift test lines that a pull request adds against the test rules of CONTRIBUTING.md.

The check reads the diff BASE_SHA...HEAD_SHA and looks only at ADDED lines of Swift test files.
Lines that exist already are never flagged. A renamed file adds no line, and a line that the same diff
removes elsewhere (a re-indented line, or a line that moves to another file) is not new. It reports file,
line and rule, and it counts the added and removed test functions for the test budget.

A deliberate exception is a comment on the same line or alone on the line above:
    // test-rule-exception: <reason of at least 20 characters>
The check prints each exception that it honors.

Usage: check_test_rules.py [--base SHA] [--head SHA] [--labels a,b,c --enforce-budget]
BASE_SHA and HEAD_SHA from the environment are the defaults of --base and --head.
"""
import argparse
import functools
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
    ("real-clock-sleep", "Inject a test clock instead of sleeping on a real clock.",
     # The C calls take a number. A bare sleep(for:) or sleep(until:) belongs to an injected sleeper.
     re.compile(r"\bTask\s*\.\s*sleep\b|\bThread\s*\.\s*sleep\b|\bNSThread\s*\.\s*sleep\b"
                r"|(?<![.\w])sleep\s*\(\s*[0-9]|(?<![.\w])(usleep|nanosleep)\s*\(")),
    # A wait of the code under test, such as readiness.wait(for: id, timeout: .seconds(2)), is not matched:
    # only XCTest expectations (an array, with or without self.) and the Dispatch waits take an array or a dispatch time.
    ("wait-with-timeout", "Wait for an injected signal, not for an expectation with a timeout.",
     re.compile(r"\bwaitForExpectations\s*\(|\bXCTWaiter\b|\bfulfillment\s*\(\s*of:|(?<!\w)(?<!func )wait\s*\(\s*for:\s*\["
                r"|\.wait\s*\(\s*(wall)?[tT]imeout:\s*(\.now\s*\(|\.distantFuture|DispatchTime|DispatchWallTime)")),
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
ELEMENT_WAIT = re.compile(r"\.waitForExistence\s*\(|\.waitForNonExistence\s*\(")
ELEMENT_WAIT_RULE = ("wait-with-timeout", "Wait for an injected signal, not for an expectation with a timeout.")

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


RANGE_BOUND = re.compile(r"\.\.[.<]\s*([0-9][0-9_]*)\b")
STRIDE_BOUND = re.compile(r"\bstride\s*\([^)]*\b(?:to|through):\s*([0-9][0-9_]*)\b")
REPEAT_COUNT = re.compile(r"(?:\bArray|\[[^\]]*\])\s*\(\s*repeating:[^)]*\bcount:\s*([0-9][0-9_]*)\b")
LOOP_CONTEXT = re.compile(r"\b(for|map|forEach|compactMap|flatMap|reduce|filter|allSatisfy|contains|stride|Array|Set)\b")
STRING_LITERAL = re.compile(r'"(?:[^"\\]|\\.)*"')
TEST_ATTRIBUTE = re.compile(r"^\s*@Test\b")
FUNCTION = re.compile(r"\bfunc\s+(`[^`]+`|\w+)\s*[(<]")
XCTEST_FUNCTION = re.compile(r"^\s*(?:(?:@\w+(?:\([^)]*\))?|override|public|private|internal|final)\s+)*func\s+(test\w*)\s*\(")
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


def code_of(line):
    """The line without string literals and without a trailing // comment."""
    text = STRING_LITERAL.sub('""', line)
    comment = text.find("//")
    return text if comment < 0 else text[:comment]


def code_lines(lines):
    """Return {line number: code} for added lines, without comments of both kinds and without string literals.

    A block comment that starts on an added line hides the following added lines until it ends. The state resets
    when the line numbers skip, because a zero-context diff does not show what lies between two hunks.
    """
    result = {}
    in_block = False
    previous = None
    for number in sorted(lines):
        if previous is not None and number != previous + 1:
            in_block = False
        previous = number
        text = STRING_LITERAL.sub('""', lines[number])
        code = []
        index = 0
        while index < len(text):
            if in_block:
                end = text.find("*/", index)
                if end < 0:
                    index = len(text)
                else:
                    in_block = False
                    index = end + 2
            elif text.startswith("//", index):
                break
            elif text.startswith("/*", index):
                in_block = True
                index += 2
            else:
                code.append(text[index])
                index += 1
        result[number] = "".join(code)
    return result


def parse_diff(text):
    """Return {path: (added, removed)}, each {line number: text}, from a zero-context unified diff."""
    files = {}
    path = None
    old_no = new_no = old_left = new_left = 0
    for raw in text.splitlines():
        if old_left or new_left:
            if raw.startswith("+"):
                files[path][0][new_no] = raw[1:]
                new_no += 1
                new_left -= 1
            elif raw.startswith("-"):
                files[path][1][old_no] = raw[1:]
                old_no += 1
                old_left -= 1
            continue
        if raw.startswith("--- "):
            old_path = raw[4:]
            path = old_path[2:] if old_path.startswith("a/") else None
        elif raw.startswith("+++ "):
            new_path = raw[4:]
            if new_path.startswith("b/"):
                path = new_path[2:]
            files.setdefault(path, ({}, {}))
        elif raw.startswith("@@"):
            match = re.match(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", raw)
            if match and path is not None:
                old_no, new_no = int(match.group(1)), int(match.group(3))
                old_left = int(match.group(2) if match.group(2) is not None else 1)
                new_left = int(match.group(4) if match.group(4) is not None else 1)
                files.setdefault(path, ({}, {}))
    return files


def test_declarations(lines):
    """Return [(line number, name, display name)] for the test functions that these lines declare.

    A Swift Testing test is an @Test attribute and the function that follows it. An XCTest test is a function whose
    name starts with test. A function right after an @Test line is counted once, with its attribute.
    """
    found = []
    attributed = set()
    for number in sorted(lines):
        if not TEST_ATTRIBUTE.match(code_of(lines[number])):
            continue
        name = None
        for ahead in range(0, LOOKAHEAD + 1):
            line = lines.get(number + ahead)
            if line is None:
                break
            function = FUNCTION.search(code_of(line))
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
        function = XCTEST_FUNCTION.match(code_of(lines[number]))
        if function:
            found.append((number, function.group(1), None))
    return sorted(found)


def exception_reason(lines, number):
    """Return (reason, valid) of the marker on this line or alone on the line above, or None without a marker."""
    for candidate, comment_only in ((number, False), (number - 1, True)):
        line = lines.get(candidate)
        if line is None:
            continue
        match = EXCEPTION.search(line)
        if not match:
            continue
        if comment_only and not line.strip().startswith("//"):
            continue
        reason = match.group(1).strip()
        return reason, len(reason) >= MIN_REASON_LENGTH
    return None


def loop_size(code):
    """The largest literal bound of a loop-like construct on this line, or 0."""
    patterns = (RANGE_BOUND, STRIDE_BOUND, REPEAT_COUNT) if LOOP_CONTEXT.search(code) else (REPEAT_COUNT,)
    bounds = [m.group(1) for pattern in patterns for m in pattern.finditer(code)]
    return max((int(bound.replace("_", "")) for bound in bounds), default=0)


def removed_pool(files):
    """The removed lines of the whole diff (every Swift file), as a count of each line without leading space."""
    return Counter(text.strip() for _, removed in files.values() for text in removed.values() if text.strip())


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


def check_added_lines(path, lines, pool=None):
    """Return (violations, exceptions) of one test file. Each is a list of tuples that start with path and line."""
    violations, exceptions = [], []
    declared = {number: (name, display) for number, name, display in test_declarations(lines)}
    moved = moved_lines(lines, pool if pool is not None else Counter())
    codes = code_lines(lines)
    for number in sorted(lines):
        code = codes[number]
        if code.strip() == "" or number in moved:
            continue
        hits = []
        for rule_id, message, pattern in RULES:
            match = pattern.search(code)
            if match:
                hits.append((rule_id, message))
        if ELEMENT_WAIT.search(code) and not is_ui_test_file(path):
            hits.append(ELEMENT_WAIT_RULE)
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
            marker = exception_reason(lines, number)
            if marker and marker[1]:
                exceptions.append((path, number, rule_id, marker[0]))
            elif marker:
                violations.append((path, number, rule_id,
                                   "%s The exception reason needs %d characters." % (message, MIN_REASON_LENGTH),
                                   lines[number].strip()))
            else:
                violations.append((path, number, rule_id, message, lines[number].strip()))
    return violations, exceptions


def git_diff(base, head):
    command = ["git", "-c", "core.quotePath=false", "diff", "--unified=0", "--no-color", "--no-ext-diff", "-M"]
    if base and subprocess.run(["git", "cat-file", "-e", base + "^{commit}"], capture_output=True).returncode == 0:
        command += [base + "..." + head, "--", "*.swift"]
    else:
        # No usable base (first push, a manual run): the last commit alone, like the whitespace check.
        command = ["git", "-c", "core.quotePath=false", "diff-tree", "-p", "--root", "-m", "--first-parent",
                   "--unified=0", "--no-color", "--no-ext-diff", "-M", head, "--", "*.swift"]
    result = subprocess.run(command, capture_output=True, text=True, errors="replace")
    if result.returncode != 0:
        raise SystemExit("git diff failed: " + result.stderr.strip())
    return result.stdout


def count_tests(files):
    """Return (added, removed): test functions by name, with a name that appears on both sides cancelled out."""
    added, removed = Counter(), Counter()
    for path, (plus, minus) in files.items():
        if not is_swift_test_file(path):
            continue
        added.update(name for _, name, _ in test_declarations(plus))
        removed.update(name for _, name, _ in test_declarations(minus))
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
    parser.add_argument("--labels", default="", help="Comma separated labels of the pull request.")
    parser.add_argument("--enforce-budget", action="store_true",
                        help="Fail when more than %d tests are added without the label %s." % (BUDGET_LIMIT, BUDGET_LABEL))
    parser.add_argument("--diff-file", help="Read this unified diff instead of running git (for tests).")
    args = parser.parse_args(argv)

    if args.diff_file:
        with open(args.diff_file, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    else:
        text = git_diff(args.base, args.head)
    files = parse_diff(text)

    violations, exceptions = [], []
    pool = removed_pool(files)
    for path in sorted(files):
        if is_swift_test_file(path):
            found, excused = check_added_lines(path, files[path][0], pool)
            violations += found
            exceptions += excused
    added, removed = count_tests(files)
    labels = {label.strip() for label in args.labels.split(",") if label.strip()}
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
