#!/usr/bin/env python3
"""Run the UI test command, copy its output to standard output, and end it after a number of different failed test cases in a row.

Usage: stop_after_failed_cases.py <limit> <command> [argument...]

The output of the command (standard output and standard error) goes to standard output; the caller keeps the log. A passed test
case ends a series. A case that fails again in a repeated iteration counts once. When <limit> different cases failed with no
passed case in between, the command ends with its whole process group and the script exits with 123. The group gets
TERM and up to 10 seconds to end (xcodebuild stops on its own then); only a member that is still alive after that
gets KILL. A broad regression then ends after <limit> cases and not after the whole suite, and the output names the failed
cases. A limit of 0 never stops the command. The script never repeats a command and changes no wait of a test.
Every other exit status is the status of the command; a command that a signal ended gives 128 plus the signal.
"""
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

# python3 -I does not put the script directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_with_timeout_retry import KILL_GRACE_SECONDS, signal_group  # noqa: E402  (ends the process group like the hang retry)

STOPPED_STATUS = 123
POLL_SECONDS = 0.05
MAX_NAMES = 30
RESULT_LINE = re.compile(r"Test Case '(.*)' (passed|failed) \(")
CASE_NAME = re.compile(r"-\[(?:[\w-]+\.)?([\w-]+) ([\w-]+)\]")


def short_name(case):
    found = CASE_NAME.fullmatch(case)
    return f"{found[1]}/{found[2]}" if found else case


def summarize(message):
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        try:
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                summary.write(message + "\n\n")
        except OSError as error:
            # The run is stopped already; a summary that cannot be written never changes the result.
            print(f"The job summary cannot be written: {error}", file=sys.stderr)


def group_gone(process):
    """True when no live member of the process group is left. The leader is reaped first, so that it no longer counts."""
    process.poll()
    try:
        os.killpg(process.pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        # macOS refuses the probe for a group that has only exited members, and for a leader that is exiting right now.
        # Once the leader is reaped nothing alive is left; before that the caller keeps polling, and the KILL after the
        # grace raises the error when the group is really alive.
        return process.returncode is not None
    return False


def end_group(process):
    """End the process group of the command: TERM, up to KILL_GRACE_SECONDS for every member to end, then KILL.

    The leader (a shell script) ends on TERM at once, and the real work (xcodebuild) runs in a child. KILL right after the
    leader would give that child no time for its own shutdown."""
    if not signal_group(process, signal.SIGTERM):
        return
    deadline = time.monotonic() + KILL_GRACE_SECONDS
    while not group_gone(process) and time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
    if not group_gone(process):
        signal_group(process, signal.SIGKILL)


def stop_command(process):
    """End the command. macOS refuses the signal for a leader that is exiting at this moment: the leader gets the grace to
    end, and then the group is checked again. A leader that stays alive although the signal is refused is an error."""
    try:
        end_group(process)
    except PermissionError as error:
        try:
            process.wait(timeout=KILL_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            raise error from None
        if not group_gone(process):
            end_group(process)


def main(argv):
    if len(argv) < 3 or not argv[1].isdigit():
        print(__doc__, file=sys.stderr)
        return 64
    limit, command = int(argv[1]), argv[2:]
    # The handlers come first: the command runs in its own process group, so a cancel of the step does not reach it, and a
    # signal that arrives while it starts must still end it. The signal is kept until the process exists.
    state = {"process": None, "signal": None}

    def forward(signum, _frame):
        state["signal"] = signum
        if state["process"] is not None:
            stop_command(state["process"])
            sys.exit(128 + signum)

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, forward)
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    state["process"] = process
    if state["signal"] is not None:
        stop_command(process)
        return 128 + state["signal"]
    failed = []
    stopped = False
    for raw in process.stdout:
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
        if stopped or not limit:
            continue
        found = RESULT_LINE.match(raw.decode("utf-8", "replace"))
        if not found:
            continue
        if found[2] == "passed":
            failed = []
        elif found[1] not in failed:
            failed.append(found[1])
            if len(failed) >= limit:
                stopped = True
                # The stop comes first; the reports follow and can never keep the command alive.
                stop_command(process)
                names = [short_name(case) for case in failed][:MAX_NAMES]
                text = "; ".join(names) + (f"; and {len(failed) - MAX_NAMES} more" if len(failed) > MAX_NAMES else "")
                print(f"::error title=UI tests stopped after {len(failed)} failed cases in a row::{text}", flush=True)
                summarize(f"UI tests: stopped after {len(failed)} different failed test cases in a row. "
                          f"The cases that did not run yet have no result. Failed: {text}.")
    process.stdout.close()
    status = process.wait()
    if stopped:
        return STOPPED_STATUS
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
