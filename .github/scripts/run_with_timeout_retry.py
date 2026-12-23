#!/usr/bin/env python3
"""Run a command with a time limit for each attempt, and run it once more when an attempt reached that limit.

Usage: run_with_timeout_retry.py <minutes> <command> [argument...]

An attempt that reached the limit ends with its whole process group: TERM, up to 10 seconds for every member to end (xcodebuild
closes its result bundle then), and KILL for a member that is still alive. Only that case is
retried once if the log and result bundle agree that every case finished its first iteration without a failure.
The replacement runs one iteration per case. Evidence that is incomplete or unreadable blocks a retry.
A command that ends by itself keeps its exit status, even if a process of its group survives KILL. A warning lists that process.
A second attempt that reaches the limit ends the script with exit status 124. The result bundle that
IOS_TEST_RESULT_BUNDLE_PATH names is moved aside before the retry, because xcodebuild refuses to write over a bundle.
A lost runner cannot be retried from inside the job; this script covers a hang of the command only.
"""
import os
import re
import select
import signal
import subprocess
import sys
import time
from pathlib import Path

# Isolated invocation omits the script directory from Python's import path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import xctest_evidence as evidence

KILL_GRACE_SECONDS = 10
POLL_SECONDS = 0.05
TIMEOUT_STATUS = 124
HOSTED_RETRY_FLAGS = "-retry-tests-on-failure -test-iterations 2"
SWIFT_RUN_START = "◇ Test run started."
SWIFT_RUN_PASS = re.compile(r"[✔━] Test run with (\d+) tests?(?: in \d+ suites?)? passed after [\d.]+ seconds\.")
SWIFT_ROW_START = re.compile(r"◇ Test case passing [1-9]\d* arguments? .+ to (.+\(.*\)) started\.")
SWIFT_CASE_START = re.compile(r"◇ Test (.+\(.*\)) started\.")
SWIFT_CASE_PASS = re.compile(r"[✔━] Test (.+\(.*\))(?: with (\d+) test cases?)? passed after [\d.]+ seconds\.")


def say(message):
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(message + "\n\n")


def signal_group(process, signum):
    """Report a vanished group. Never retry a command while group cleanup is uncertain."""
    try:
        os.killpg(process.pid, signum)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        # Darwin's killpg1 can return EPERM when the group still exists but has no live members.
        # Reap the leader first. Probe with signal 0 only. Require ESRCH before allowing another attempt.
        if sys.platform == "darwin":
            for delay in (0, 0.001, 0.01, 0.1):
                if delay:
                    time.sleep(delay)
                if process.poll() is None:
                    continue
                try:
                    os.killpg(process.pid, 0)
                except ProcessLookupError:
                    return False
                except PermissionError:
                    continue
                break
        raise


def group_gone(process):
    """True when no live member of the process group is left. The leader is reaped first, so that it no longer counts."""
    process.poll()
    try:
        os.killpg(process.pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        # Reaping the leader does not prove that its descendants have ended.
        pass
    return False


def end_group(process):
    """End the process group of the command: TERM, up to KILL_GRACE_SECONDS for every member to end, then KILL.

    The leader (a shell script) ends on TERM at once, and the real work (xcodebuild) runs in a child. KILL right after the
    leader would take the grace away from that child and leave its result bundle without screenshots and hierarchies.
    The last KILL also covers a child that outlives its leader. Return whether TERM was delivered, or raise when the
    end of the group is unconfirmed."""
    if not signal_group(process, signal.SIGTERM):
        return False
    deadline = time.monotonic() + KILL_GRACE_SECONDS
    while not group_gone(process) and time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
    if signal_group(process, signal.SIGKILL):
        deadline = time.monotonic() + KILL_GRACE_SECONDS
        while not group_gone(process):
            if time.monotonic() >= deadline:
                raise RuntimeError("The test process group did not end after KILL.")
            time.sleep(POLL_SECONDS)
    return True


def report_survivors(process, error):
    print(f"::warning title=Processes outlived the test command::{error}", file=sys.stderr)
    try:
        # The command leads its own session, so its process ID selects the whole group.
        subprocess.run(["ps", "-o", "pid,ppid,stat,comm", "-g", str(process.pid)], stdout=sys.stderr, timeout=KILL_GRACE_SECONDS)
    except (OSError, subprocess.SubprocessError) as failure:
        print(f"Cannot list the processes: {failure}", file=sys.stderr)


def discard_stdout():
    # Prevent a second broken pipe when Python flushes standard output at exit.
    with open(os.devnull, "wb") as sink:
        os.dup2(sink.fileno(), sys.stdout.fileno())


def copy_output(process, capture):
    chunk = os.read(process.stdout.fileno(), 65536)
    if not chunk:
        return False
    capture.write(chunk)
    try:
        sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        discard_stdout()
        raise
    return True


def run_attempt(command, seconds, capture=None, *, env=None):
    """Return None only after a timeout with confirmed cleanup and a complete capture."""
    process, interrupted, status = None, None, None
    capture_error, group_ended = False, True

    def cancel(signum, _frame):
        nonlocal interrupted
        if interrupted is None:
            interrupted = signum

    handlers = {signum: signal.signal(signum, cancel) for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        try:
            options = {"stdout": subprocess.PIPE, "stderr": subprocess.STDOUT} if capture is not None else {}
            process = subprocess.Popen(command, start_new_session=True, env=env, **options)
            deadline = time.monotonic() + seconds
            copying = capture is not None
            if copying:
                os.set_blocking(process.stdout.fileno(), False)
            while interrupted is None:
                if capture is not None:
                    status = process.poll()
                    if status is not None:
                        break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                interval = min(remaining, POLL_SECONDS)
                if copying:
                    if select.select([process.stdout], [], [], interval)[0]:
                        copying = copy_output(process, capture)
                    continue
                try:
                    status = process.wait(timeout=interval)
                    break
                except subprocess.TimeoutExpired:
                    continue
        except OSError as error:
            if process is None or capture is None:
                raise
            capture_error = True
            print(f"Cannot capture test output: {error}", file=sys.stderr)
        finally:
            if process is not None:
                try:
                    if capture is not None and status is None:
                        # Reap a leader that exited on the deadline, even when a descendant kept the pipe open.
                        status = process.poll()
                    if capture is not None or status is None or status < 0 or interrupted is not None:
                        try:
                            signalled = end_group(process)
                            waited = process.wait()
                            # A signal sent to a descendant is not evidence that the deadline ended the leader.
                            if status is None and (not signalled or waited not in (-signal.SIGTERM, -signal.SIGKILL)):
                                status = waited
                        except (OSError, RuntimeError) as error:
                            # Only a timeout can start another attempt, so only a timeout needs the end of the group.
                            if status is None:
                                raise
                            group_ended = False
                            report_survivors(process, error)
                    if capture is not None and not capture_error:
                        try:
                            while copy_output(process, capture):
                                pass
                            capture.flush()
                        except OSError as error:
                            # A survivor holds the pipe open. An empty pipe is then the end of the output.
                            if group_ended or not isinstance(error, BlockingIOError):
                                capture_error = True
                                print(f"Cannot finish capturing test output: {error}", file=sys.stderr)
                except (OSError, RuntimeError) as error:
                    if interrupted is None:
                        raise
                    print(f"Test process cleanup could not be confirmed: {error}", file=sys.stderr)
                finally:
                    if capture is not None:
                        process.stdout.close()
        if interrupted is not None:
            return 128 + interrupted
        if capture_error:
            return 74
        return 128 - status if status is not None and status < 0 else status
    finally:
        for signum, handler in handlers.items():
            signal.signal(signum, handler)


def swift_pass_count(text):
    """Count paired Swift Testing functions in one run. Reject incomplete or repeated records."""
    started, reported = False, None
    active, passed = {}, set()
    for line in text.splitlines():
        line = evidence.record_text(line)
        if line.startswith("✘ "):
            raise ValueError("a Swift Testing failure was recorded")
        if not re.match(r"^[◇✔━] Test ", line):
            continue
        if reported is not None:
            raise ValueError("a Swift Testing event followed the run verdict")
        if line == SWIFT_RUN_START and not started:
            started = True
        elif not started:
            raise ValueError("a Swift Testing event preceded the run start")
        elif match := SWIFT_RUN_PASS.fullmatch(line):
            reported = int(match[1])
        elif match := SWIFT_ROW_START.fullmatch(line):
            if match[1] not in active:
                raise ValueError("a Swift Testing argument row has no active function")
            active[match[1]] += 1
        elif (match := SWIFT_CASE_START.fullmatch(line)) and match[1] not in active and match[1] not in passed:
            active[match[1]] = 0
        elif (match := SWIFT_CASE_PASS.fullmatch(line)) and match[1] in active:
            if active.pop(match[1]) != int(match[2] or 0):
                raise ValueError("the Swift Testing argument count does not match the function verdict")
            passed.add(match[1])
        else:
            raise ValueError("an ambiguous Swift Testing record")
    if active or (started and reported != len(passed)):
        raise ValueError("the Swift Testing case count does not match the run verdict")
    return len(passed)


def can_retry_bundle(bundle, log):
    """Require a passing bundle and a complete, matching record of every attempted case."""
    if not bundle or not log:
        return False
    try:
        summary = evidence.read_summary(Path(bundle), timeout=30)
        counts = evidence.summary_counts(summary)
        _, passed, failed, skipped, expected = counts
        text = evidence.plain(Path(log).read_text(encoding="utf-8"))
        if any(evidence.CASE_ERROR.search(line) or evidence.ERROR_DIAGNOSTIC.search(line)
               or evidence.CRASH_DIAGNOSTIC.search(line) or evidence.RUNNER_ERROR.fullmatch(line)
               or evidence.FAILED_TEST_RUN.search(line) for line in map(evidence.record_text, text.splitlines())):
            return False
        if not evidence.configurations_agree(summary, counts):
            return False
        cases = evidence.case_results(text, require_complete=True)
        swift_passed = swift_pass_count(text)
    except (evidence.EvidenceError, OSError, ValueError):
        return False
    if failed or expected or not passed or summary.get("testFailures") != [] or summary.get("result") != "Passed":
        return False
    if any(results not in (["passed"], ["skipped"]) for results in cases.values()):
        return False
    return (sum(results == ["passed"] for results in cases.values()) + swift_passed == passed
            and sum(results == ["skipped"] for results in cases.values()) == skipped)


def move_bundle_aside():
    bundle = os.environ.get("IOS_TEST_RESULT_BUNDLE_PATH", "")
    if bundle and os.path.exists(bundle):
        os.rename(bundle, bundle.removesuffix(".xcresult") + "-attempt1.xcresult")


def main(argv):
    try:
        return run_command(argv)
    except BrokenPipeError:
        discard_stdout()
        print("Cannot write the test status to standard output.", file=sys.stderr)
        return 74


def run_command(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 64
    try:
        minutes = float(argv[1])
    except ValueError:
        minutes = 0
    if minutes <= 0:
        print("The time limit must be a positive number of minutes.", file=sys.stderr)
        return 64
    log = os.environ.get("IOS_TEST_ATTEMPT_LOG")
    flags = os.environ.get("IOS_TEST_EXTRA_XCODEBUILD_ARGS", "")
    for attempt in (1, 2):
        options = {} if attempt == 1 else {"env": dict(os.environ, IOS_TEST_EXTRA_XCODEBUILD_ARGS="")}
        try:
            if log:
                with open(log, "wb" if attempt == 1 else "ab") as capture:
                    status = run_attempt(argv[2:], minutes * 60, capture, **options)
            else:
                status = run_attempt(argv[2:], minutes * 60, **options)
        except OSError as error:
            print(f"Cannot run or capture the test command: {error}", file=sys.stderr)
            return 74
        if status is not None:
            if attempt == 2:
                say(f"Attempt 2 ended with exit status {status}.")
            return status
        if attempt == 1:
            bundle = os.environ.get("IOS_TEST_RESULT_BUNDLE_PATH")
            if flags not in ("", HOSTED_RETRY_FLAGS) or not can_retry_bundle(bundle, log):
                say("Attempt 1 reached its time limit. Its test results failed or could not be verified. No retry starts.")
                return TIMEOUT_STATUS
            say(f"Attempt 1 reached its time limit of {minutes:g} minutes and was ended. The command runs once more.")
            print(f"::warning title=A hosted run reached its step limit::attempt 1 of {os.path.basename(argv[2])} was ended after {minutes:g} minutes", flush=True)
            move_bundle_aside()
    say(f"Attempt 2 also reached the time limit of {minutes:g} minutes and was ended.")
    return TIMEOUT_STATUS


if __name__ == "__main__":
    sys.exit(main(sys.argv))
