#!/usr/bin/env python3
"""Run a command with a time limit for each attempt, and run it once more when an attempt reached that limit.

Usage: run_with_timeout_retry.py <minutes> <command> [argument...]

An attempt that reached the limit ends with its whole process group: TERM, up to 10 seconds for every member to end (xcodebuild
closes its result bundle then), and KILL for a member that is still alive. Only that case is
retried once if the configured result bundle confirms that no case failed. An unreadable bundle blocks a retry.
A command that ends by itself keeps its exit status.
A second attempt that reaches the limit ends the script with exit status 124. The result bundle that
IOS_TEST_RESULT_BUNDLE_PATH names is moved aside before the retry, because xcodebuild refuses to write over a bundle.
A lost runner cannot be retried from inside the job; this script covers a hang of the command only.
"""
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

# Isolated invocation omits the script directory from Python's import path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import nightly_ui_evidence as evidence
from package_test_retry import SWIFT_TESTING_FAILED, case_results, plain

KILL_GRACE_SECONDS = 10
POLL_SECONDS = 0.05
TIMEOUT_STATUS = 124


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
        if sys.platform == "darwin" and process.poll() is not None:
            for delay in (0.001, 0.01, 0.1):
                time.sleep(delay)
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
        # macOS refuses the probe for a group that has only exited members, and for a leader that is exiting right now.
        # Once the leader is reaped nothing alive is left; before that the caller keeps polling.
        return process.returncode is not None
    return False


def end_group(process):
    """End the process group of the command: TERM, up to KILL_GRACE_SECONDS for every member to end, then KILL.

    The leader (a shell script) ends on TERM at once, and the real work (xcodebuild) runs in a child. KILL right after the
    leader would take the grace away from that child and leave its result bundle without screenshots and hierarchies.
    The last KILL also covers a child that outlives its leader, and it raises when the end of the group is not confirmed."""
    if not signal_group(process, signal.SIGTERM):
        return
    deadline = time.monotonic() + KILL_GRACE_SECONDS
    while not group_gone(process) and time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
    if signal_group(process, signal.SIGKILL):
        deadline = time.monotonic() + KILL_GRACE_SECONDS
        while not group_gone(process):
            if time.monotonic() >= deadline:
                raise RuntimeError("The test process group did not end after KILL.")
            time.sleep(POLL_SECONDS)


class CommandInterrupted(BaseException):
    pass


def run_attempt(command, seconds):
    """The exit status of the command, or None when it reached the limit and its process group was ended."""
    process = None
    interrupted = None

    def cancel(signum, _frame):
        nonlocal interrupted
        if interrupted is None:
            interrupted = signum
            if process is not None:
                raise CommandInterrupted

    handlers = {signum: signal.signal(signum, cancel) for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        process = subprocess.Popen(command, start_new_session=True)
        try:
            if interrupted is not None:
                raise CommandInterrupted
            status = process.wait(timeout=seconds)
            if status < 0:
                end_group(process)
                return 128 - status
            return status
        except (CommandInterrupted, subprocess.TimeoutExpired):
            retiring, process = process, None
            end_group(retiring)
            retiring.wait()
            return 128 + interrupted if interrupted is not None else None
    finally:
        for signum, handler in handlers.items():
            signal.signal(signum, handler)


def can_retry_bundle(bundle, log):
    """An interrupted test run needs affirmative evidence that it left no failed cases."""
    try:
        summary = evidence.read_summary(Path(bundle), timeout=30)
        total, _, failed, _, _ = evidence.summary_counts(summary)
        if log:
            text = Path(log).read_text(encoding="utf-8", errors="replace")
            if SWIFT_TESTING_FAILED.search(plain(text)) or any(
                results[-2:] == ["failed", "failed"] for results in case_results(text).values()
            ):
                return False
    except (evidence.EvidenceError, OSError):
        return False
    return failed == 0 and summary.get("testFailures") == [] and (total == 0 or summary.get("result") == "Passed")


def move_bundle_aside():
    bundle = os.environ.get("IOS_TEST_RESULT_BUNDLE_PATH", "")
    if bundle and os.path.exists(bundle):
        os.rename(bundle, bundle.removesuffix(".xcresult") + "-attempt1.xcresult")


def main(argv):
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
    for attempt in (1, 2):
        status = run_attempt(argv[2:], minutes * 60)
        if status is not None:
            if attempt == 2:
                say(f"Attempt 2 ended with exit status {status}.")
            return status
        if attempt == 1:
            bundle = os.environ.get("IOS_TEST_RESULT_BUNDLE_PATH")
            if bundle and not can_retry_bundle(bundle, os.environ.get("IOS_TEST_ATTEMPT_LOG")):
                say("Attempt 1 reached its time limit. Its test results failed or could not be verified. No retry starts.")
                return TIMEOUT_STATUS
            say(f"Attempt 1 reached its time limit of {minutes:g} minutes and was ended. The command runs once more.")
            print(f"::warning title=A hosted run reached its step limit::attempt 1 of {os.path.basename(argv[2])} was ended after {minutes:g} minutes", flush=True)
            move_bundle_aside()
    say(f"Attempt 2 also reached the time limit of {minutes:g} minutes and was ended.")
    return TIMEOUT_STATUS


if __name__ == "__main__":
    sys.exit(main(sys.argv))
