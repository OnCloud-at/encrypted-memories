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
from pathlib import Path

# python3 -I does not put the script directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_with_timeout_retry import KILL_GRACE_SECONDS, end_group, group_gone  # noqa: E402  (the one way to end a process group)

STOPPED_STATUS = 123
MAX_NAMES = 30
CASE_NAME = re.compile(r"-\[(?:[\w-]+\.)*([\w-]+) ([\w-]+)\]")
SERIAL_EVENT = re.compile(rf"Test Case '(?P<case>{CASE_NAME.pattern})' "
                          r"(?:(?P<start>started)\.|(?P<result>passed|failed|skipped) \([0-9.]+ seconds\)\.)$")
PARALLEL_RESULT = re.compile(r"^Test case '(?P<case>(?:[\w-]+\.)+[\w-]+\(\))' "
                             r"(?P<result>passed|failed|skipped) on '[^']+'(?: \([0-9.]+ seconds\))?$")


def case_result(line, active):
    """XCTest can attach a diagnostic prefix to a serial event. Pair its verdict with a real case start."""
    if event := SERIAL_EVENT.search(line):
        case = event["case"]
        if event["start"]:
            active.add(case)
        elif case in active:
            active.remove(case)
            return case, event["result"]
    elif event := PARALLEL_RESULT.fullmatch(line):
        return event["case"], event["result"]
    return None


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
        if state["signal"] is not None:
            return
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
        process.stdout.close()
        process.wait()
        return 128 + state["signal"]
    failed, active = [], set()
    failed_iterations = {}
    annotate = os.environ.get("GITHUB_ACTIONS") == "true"
    iterations = 2 if "-retry-tests-on-failure" in os.environ.get("IOS_TEST_EXTRA_XCODEBUILD_ARGS", "").split() else 1
    stopped = False
    try:
        for raw in process.stdout:
            sys.stdout.buffer.write(raw)
            sys.stdout.buffer.flush()
            if stopped or not (event := case_result(raw.decode("utf-8", "replace").rstrip("\r\n"), active)):
                continue
            case, result = event
            if result == "passed":
                failed.clear()
                failed_iterations.pop(case, None)
            elif result == "failed" and annotate:
                count = failed_iterations.get(case, 0) + 1
                failed_iterations[case] = count
                if count == iterations:
                    print(f"::error title=UI test case failed::{short_name(case)}", flush=True)
            if limit and result == "failed" and case not in failed:
                failed.append(case)
                if len(failed) >= limit:
                    stopped = True
                    stop_command(process)
                    names = [short_name(case) for case in failed][:MAX_NAMES]
                    text = "; ".join(names) + (f"; and {len(failed) - MAX_NAMES} more" if len(failed) > MAX_NAMES else "")
                    print(f"::error title=UI tests stopped after {len(failed)} failed cases in a row::{text}", flush=True)
                    summarize(f"UI tests: stopped after {len(failed)} different failed test cases in a row. "
                              f"The cases that did not run yet have no result. Failed: {text}.")
    except BrokenPipeError:
        stop_command(process)
        # Avoid a second broken pipe when Python flushes standard output at exit.
        with open(os.devnull, "wb") as sink:
            os.dup2(sink.fileno(), sys.stdout.fileno())
        return 128 + signal.SIGPIPE
    except BaseException:
        if state["signal"] is None:
            stop_command(process)
        raise
    finally:
        process.stdout.close()
        process.wait()
    status = process.returncode
    if stopped:
        return STOPPED_STATUS
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
