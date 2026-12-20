#!/usr/bin/env bash
# Tests of run_ui_tests_with_retry.sh, runner_state.sh and run_with_runner_samples.sh with a fake test command and a fake xcrun.
#
# Matched strings, as defined in the wrapper:
#   bootstrap failure: a line that starts with "<Name>-Runner (<pid>) encountered an error (Early unexpected exit,
#                      operation never finished bootstrapping" or
#                      "...(The test runner crashed while preparing to run tests"
#   preflight failure: SpringBoard denied launch of the UI runner itself because it was busy
#   test case observed: a case started or reported its result anywhere in the output of attempt 1
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wrapper="$here/run_ui_tests_with_retry.sh"
state="$here/runner_state.sh"
work="$(mktemp -d)"
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
# The runner-state checks outside new_case must not inspect a developer's real simulators.
mkdir "$work/bin"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/xcrun"
chmod +x "$work/bin/xcrun"
real_python="$(command -v python3)"
export PATH="$work/bin:$PATH"
failures=0
# The hygiene job runs this test inside a step that has a real step summary and step output. No call of the test
# may write there, so every call inherits files of the test, and the real files are compared at the end.
real_summary="${GITHUB_STEP_SUMMARY:-}"
real_output="${GITHUB_OUTPUT:-}"
file_size() { if [[ -n "$1" && -f "$1" ]]; then wc -c < "$1" | tr -d ' '; else echo 0; fi; }
real_summary_size="$(file_size "$real_summary")"
real_output_size="$(file_size "$real_output")"
export GITHUB_STEP_SUMMARY="$work/step-summary" GITHUB_OUTPUT="$work/step-output"
: > "$GITHUB_STEP_SUMMARY"; : > "$GITHUB_OUTPUT"
uuid='0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9'
other_uuid='1B2C3D4E-5F60-7182-93A4-B5C6D7E8F900'

fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
expect() { # description expected actual
  if [[ "$2" != "$3" ]]; then fail "$1: expected [$2], got [$3]"; fi
}
contains() { # description file text
  grep -q -F -- "$3" "$2" || fail "$1: [$3] missing in $2"
}
lacks() { # description file text
  if grep -q -F -- "$3" "$2"; then fail "$1: [$3] found in $2"; fi
}

bootstrap_line=$'\tEncryptedMemoriesMobileUITests-Runner (69288) encountered an error (Early unexpected exit, '
bootstrap_line+='operation never finished bootstrapping - no restart will be attempted. '
bootstrap_line+='(Underlying Error: The test runner crashed while preparing to run tests: Runner at handleStalledWait))'
empty_result='{"result":"unknown","totalTestCount":0,"passedTests":0,"failedTests":0,"skippedTests":0,"expectedFailures":0,"testFailures":[]}'

# A scenario: a directory with a fake xcrun, a fake test command that plays one script per attempt, and the CI files.
new_case() {
  case_dir="$work/$1"
  rm -rf "$case_dir"
  mkdir -p "$case_dir/bin" "$case_dir/temp"
  : > "$case_dir/calls"
  : > "$case_dir/xcrun-calls"
  printf '%s\n' "$empty_result" > "$case_dir/result"
  cat > "$case_dir/bin/xcrun" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == xcresulttool ]]; then
  [[ "\$*" == "xcresulttool get test-results summary --path \$IOS_TEST_RESULT_BUNDLE_PATH" ]] || exit 64
  cat "$case_dir/result"
  exit \${FAKE_RESULT_STATUS:-0}
fi
echo "\$*" >> "$case_dir/xcrun-calls"
# A hanging simctl: exec, so the alarm of the caller ends the sleep itself.
[[ -z "\${FAKE_XCRUN_HANG:-}" ]] || exec sleep 30
if [[ "\$*" == *"list devices booted"* ]]; then
  echo "    Zz Test Phone (11111111-2222-3333-4444-555555555555) (Booted)"
fi
exit \${FAKE_XCRUN_STATUS:-0}
EOF
  cat > "$case_dir/fake-tests" <<EOF
#!/usr/bin/env bash
# Play the script of this attempt: "<exit status>|<output>" with \n for new lines; keep the bundle like xcodebuild.
n=\$(( \$(wc -l < "$case_dir/calls") + 1 ))
echo "attempt \$n" >> "$case_dir/calls"
if [[ "\$n" == 2 ]]; then cp "\${GITHUB_OUTPUT:-/dev/null}" "$case_dir/output-at-attempt-2"; fi
if [[ -e "\$IOS_TEST_RESULT_BUNDLE_PATH" ]]; then echo "bundle exists at attempt \$n" >> "$case_dir/calls"; exit 99; fi
mkdir -p "\$IOS_TEST_RESULT_BUNDLE_PATH"
line="\$(sed -n "\${n}p" "$case_dir/script")"
printf '%b\n' "\${line#*|}"
exit "\${line%%|*}"
EOF
  chmod +x "$case_dir/bin/xcrun" "$case_dir/fake-tests"
  : > "$case_dir/summary"
  : > "$case_dir/output"
}

run_case() { # extra environment assignments are passed as arguments
  env PATH="$case_dir/bin:$PATH" RUNNER_TEMP="$case_dir/temp" GITHUB_STEP_SUMMARY="$case_dir/summary" \
    GITHUB_OUTPUT="$case_dir/output" IOS_TEST_RESULT_BUNDLE_PATH="$case_dir/temp/ios-ui.xcresult" "$@" \
    bash "$wrapper" "$case_dir/fake-tests" > "$case_dir/stdout" 2>&1
  status=$?
}
attempts() { wc -l < "$case_dir/calls" | tr -d ' '; }
destination="[ios-tests] scheme: EncryptedMemoriesMobileCI, destination: platform=iOS Simulator,id=$uuid"

# 1. A pass needs no retry.
new_case pass
printf '0|%s\n' "all tests passed" > "$case_dir/script"
run_case
expect 'pass: exit' 0 "$status"; expect 'pass: attempts' 1 "$(attempts)"
lacks 'pass: no warning' "$case_dir/stdout" '::warning'; expect 'pass: no output flag' '' "$(cat "$case_dir/output")"

# 1b. Without a command the wrapper refuses to run.
new_case no_command
env PATH="$case_dir/bin:$PATH" RUNNER_TEMP="$case_dir/temp" bash "$wrapper" > "$case_dir/stdout" 2>&1
expect 'no command: exit' 64 "$?"
contains 'no command: usage message' "$case_dir/stdout" 'Usage:'

# 2. The runner bootstrap failure before any test case: one retry, the first bundle and log are kept.
new_case bootstrap
{
  printf '65|%s\\n%s\n' "$destination" "$bootstrap_line"
  printf '0|%s\n' 'second attempt passes'
} > "$case_dir/script"
run_case
expect 'bootstrap: exit' 0 "$status"; expect 'bootstrap: attempts' 2 "$(attempts)"
lacks 'bootstrap: bundle moved before attempt 2' "$case_dir/calls" 'bundle exists'
[[ -d "$case_dir/temp/ios-ui-attempt1.xcresult" ]] || fail 'bootstrap: the bundle of attempt 1 is kept'
[[ -f "$case_dir/temp/ios-ui-attempt1.log" && -f "$case_dir/temp/ios-ui-attempt2.log" ]] \
  || fail 'bootstrap: both logs are kept'
contains 'bootstrap: warning annotation' "$case_dir/stdout" '::warning title=iOS UI tests were retried::'
contains 'bootstrap: summary of the retry' "$case_dir/summary" \
  'attempt 1 ended with the XCTest runner bootstrap failure'
contains 'bootstrap: summary of the result' "$case_dir/summary" 'attempt 2 passed after the retry'
contains 'bootstrap: step output' "$case_dir/output" 'retried=true'
contains 'bootstrap: step output exists before attempt 2 starts' "$case_dir/output-at-attempt-2" 'retried=true'
expect 'bootstrap: only the simulator of the log is shut down' "simctl shutdown $uuid" "$(cat "$case_dir/xcrun-calls")"

# 3. The same signature after a test case started is not retried.
new_case started
printf '65|%s\\n%s\\n%s\n' "$destination" "Test Case '-[Suite testOne]' started." "$bootstrap_line" > "$case_dir/script"
run_case
expect 'started: exit' 65 "$status"; expect 'started: attempts' 1 "$(attempts)"
lacks 'started: no warning' "$case_dir/stdout" '::warning'

# A failed simulator preflight has no runner PID. "Testing started" alone does not mean a case ran.
busy_line=$'\tEncryptedMemoriesMobileUITests-Runner encountered an error (Failed to install or launch the test runner. '
busy_line+='(Underlying Error: Simulator device failed to launch at.oncloud.encryptedmemories.uitests.xctrunner. '
busy_line+='The request was denied by service delegate (SBMainWorkspace) for reason: Busy ("Application failed preflight checks").))'
runner='EncryptedMemoriesMobileUITests-Runner encountered an error'
failure="${busy_line#*error (}"
failure="${failure%)}"
failure="${failure//\"/\\\"}"
issue="{\"targetName\":\"EncryptedMemoriesMobileUITests\",\"testName\":\"$runner\",\"testIdentifierString\":\"$runner\",\"failureText\":\"$failure\"}"
one_failure='"passedTests":0,"failedTests":1,"skippedTests":0,"expectedFailures":0'
device="\"devicesAndConfigurations\":[{$one_failure}]"
failed="{\"result\":\"Failed\",\"totalTestCount\":1,$device,$one_failure,"
new_case busy_preflight
# Xcode counts a launch refusal as one synthetic failure even when no test started.
printf '%s\n' "$failed\"testFailures\":[$issue]}" > "$case_dir/result"
{ printf '65|%s\\n%s\\nTesting started\n' "$destination" "$busy_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case
expect 'busy preflight: exit' 0 "$status"; expect 'busy preflight: attempts' 2 "$(attempts)"
expect 'busy preflight: shutdown only the destination' "simctl shutdown $uuid" "$(cat "$case_dir/xcrun-calls")"
# A complete result can contradict a log that shows only the launch refusal.
for result in 'unreadable' 'not JSON' '{}' \
    '{"result":"Failed","totalTestCount":1,"passedTests":1,"failedTests":0,"skippedTests":0,"expectedFailures":0,"testFailures":[]}' \
    '{"result":"Failed","totalTestCount":1,"passedTests":0,"failedTests":0,"skippedTests":1,"expectedFailures":0,"testFailures":[]}' \
    "${empty_result/unknown/Passed}" "${failed/Failed/Passed}\"testFailures\":[$issue]}" \
    "${empty_result/0/false}" "${empty_result%\}},$device}" \
    "$failed\"testFailures\":[]}" "$failed\"testFailures\":[$issue,$issue]}" \
    "$failed\"testFailures\":[${issue//$runner/Suite.testOne}]}" \
    "$failed\"testFailures\":[${issue/Busy/Denied}]}"; do
  new_case conflicting_result
  { printf '65|%s\\n%s\n' "$destination" "$busy_line"; printf '0|ok\n'; } > "$case_dir/script"
  if [[ "$result" == unreadable ]]; then
    run_case FAKE_RESULT_STATUS=1
  else
    printf '%s\n' "$result" > "$case_dir/result"
    run_case
  fi
  expect "bundle prevents retry [$result]" 1 "$(attempts)"
  expect 'bundle preserves original exit' 65 "$status"
  expect 'no shutdown on conflicting results' '' "$(cat "$case_dir/xcrun-calls")"
  expect 'no retry output on conflicting results' '' "$(cat "$case_dir/output")"
done
for line in "${busy_line/Busy/Denied}" "${busy_line/.uitests.xctrunner/}" "app: $busy_line" \
    "Test Case '-[Suite testOne]' started.\\n$busy_line" "Test case 'Suite.testOne()' failed on 'Phone'\\n$bootstrap_line" \
    "Test Case '-[Suite testOne]' failed (0.3 seconds).\\n$busy_line" "error: -[Suite testOne] : assertion failed\\n$busy_line"; do
  new_case not_preflight
  { printf '65|%s\n' "$line"; printf '0|ok\n'; } > "$case_dir/script"
  run_case
  expect "no preflight retry [$line]" 1 "$(attempts)"; expect 'original failure' 65 "$status"
done
new_case interrupted
{ printf '143|%s\n' "$busy_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case
expect 'interruption is final' 1 "$(attempts)"; expect 'signal exit' 143 "$status"
new_case incomplete_log
printf '#!/usr/bin/env bash\n/usr/bin/tee "$@"\nexit 1\n' > "$case_dir/bin/tee"
chmod +x "$case_dir/bin/tee"
{ printf '65|%s\n' "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case
expect 'failed log capture prevents retry' 1 "$(attempts)"; expect 'failed capture keeps original failure' 65 "$status"

new_case recovered_case
row="Test Case '-[Photo.Menu testOpen]'"
printf '0|%s failed (61.2 seconds).\\n%s passed (12.0 seconds).\n' "$row" "$row" > "$case_dir/script"
run_case
expect 'one successful command' 1 "$(attempts)"; expect 'recovered case: exit' 0 "$status"
contains 'case retry visible on green' "$case_dir/summary" 'Passed after a failure'
contains 'case retry names the journey' "$case_dir/summary" 'Photo.Menu testOpen'
lacks 'no second launch of the suite' "$case_dir/output" 'retried=true'

new_case failed_report
# Only the timing report breaks; every other script of the wrapper runs with the real interpreter.
printf '#!/usr/bin/env bash\n[[ "$*" == *report_test_durations* ]] && exit 2\nexec %q "$@"\n' "$real_python" > "$case_dir/bin/python3"
chmod +x "$case_dir/bin/python3"
printf '65|%s failed (1.2 seconds).\n' "$row" > "$case_dir/script"
run_case
expect 'the UI result survives a broken timing report' 65 "$status"
contains 'unavailable timing report' "$case_dir/stdout" 'UI timing report unavailable'

# 6. Fail fast: the run ends after a number of different failed test cases in a row (stop_after_failed_cases.py).
case_line() { # test method, result
  printf "Test Case '-[EncryptedMemoriesMobileUITests.MobileLibraryUITests %s]' %s (301.250 seconds).\n" "$1" "$2"
}
# XCTest can write a terminal event immediately after an interrupted diagnostic.
case_start() {
  printf "Test Case '-[EncryptedMemoriesMobileUITests.MobileLibraryUITests %s]' started.\n" "$1"
}
case_event() { case_start "$1"; case_line "$@"; }
# The fake command prints the lines of "$case_dir/stream". With a mode (third argument) it then waits and prints a last line that
# must never show: "hang" is a shell and a sleep that both end on TERM, "grace" leaves a child that needs one second after TERM.
# A fourth argument is one more environment assignment for the run.
fail_fast_case() { # name, limit, [mode], [assignment]; the lines are on stdin
  new_case "$1"
  cat > "$case_dir/stream"
  cat > "$case_dir/fake-tests" <<FAKE
#!/usr/bin/env bash
echo "attempt" >> "$case_dir/calls"
if [[ "\${FAKE_MODE:-}" == grace ]]; then
  # The leader ends on TERM at once; the child cleans up like xcodebuild that closes its result bundle. The lines come after
  # the child has installed its trap.
  ( trap 'echo "child got TERM"; sleep 1; echo "child cleanup done"; exit 0' TERM; : > "$case_dir/child-ready"; for _ in \$(seq 150); do sleep 0.2; done ) &
  until [[ -e "$case_dir/child-ready" ]]; do sleep 0.05; done
fi
cat "$case_dir/stream"
if [[ "\${FAKE_MODE:-}" == hang ]]; then sleep 30; echo "NEVER SEEN"; fi
if [[ "\${FAKE_MODE:-}" == grace ]]; then wait; echo "NEVER SEEN"; fi
exit "\${FAKE_STATUS:-65}"
FAKE
  chmod +x "$case_dir/fake-tests"
  run_case UI_TEST_FAIL_FAST_AFTER="$2" ${3:+FAKE_MODE=$3} ${4:+"$4"}
}
fail_fast_case stops 3 hang < <(case_event testA failed; case_event testB failed; case_event testC failed)
expect 'fail fast: exit status' 123 "$status"; expect 'fail fast: one attempt' 1 "$(attempts)"
contains 'fail fast: names the cases' "$case_dir/stdout" 'MobileLibraryUITests/testA; MobileLibraryUITests/testB; MobileLibraryUITests/testC'
contains 'fail fast: annotation' "$case_dir/stdout" '::error title=UI tests stopped after 3 failed cases in a row::'
contains 'fail fast: summary' "$case_dir/summary" 'stopped after 3 different failed test cases in a row'
lacks 'fail fast: the hung command is ended' "$case_dir/stdout" 'NEVER SEEN'
lacks 'fail fast: the log has no later output' "$case_dir/temp/ios-ui-attempt1.log" 'NEVER SEEN'
lacks 'fail fast: no retry warning' "$case_dir/stdout" 'were retried'

# The shell leader ends on TERM at once; its child gets the grace to clean up before KILL (the output is in the log).
fail_fast_case grace 3 grace < <(case_event testA failed; case_event testB failed; case_event testC failed)
expect 'fail fast: grace: exit status' 123 "$status"
contains 'fail fast: grace: the child got TERM' "$case_dir/temp/ios-ui-attempt1.log" 'child got TERM'
contains 'fail fast: grace: the child cleaned up before KILL' "$case_dir/temp/ios-ui-attempt1.log" 'child cleanup done'
lacks 'fail fast: grace: the leader does not go on' "$case_dir/stdout" 'NEVER SEEN'

# A job summary that cannot be written never keeps the command alive or changes the result.
fail_fast_case summary_fails 3 hang "GITHUB_STEP_SUMMARY=$case_dir/no/such/folder/summary" \
  < <(case_event testA failed; case_event testB failed; case_event testC failed)
expect 'fail fast: unwritable summary: exit status' 123 "$status"
lacks 'fail fast: unwritable summary: the hung command is ended' "$case_dir/stdout" 'NEVER SEEN'
contains 'fail fast: unwritable summary: said so' "$case_dir/stdout" 'The job summary cannot be written'

# The command can end by itself at the moment of the stop; the stop still counts and nothing crashes.
fail_fast_case ends_itself 3 "" < <(case_event testA failed; case_event testB failed; case_event testC failed)
expect 'fail fast: a command that ended by itself' 123 "$status"
lacks 'fail fast: no traceback' "$case_dir/stdout" 'Traceback'
# On macOS the signal for a leader that exits at this moment, or for a group of exited processes, fails with a permission
# error. That race cannot be forced with a real command, so the failing signal is simulated. A leader that ends within the
# grace is no error; a leader that stays alive although the signal is refused is raised.
stop_probe() { # "ends" for a leader that ends, "lives" for a leader that stays
  "$real_python" -I -c "
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import run_with_timeout_retry as shared
import stop_after_failed_cases as stop
def refused(process, signum):
    raise PermissionError(1, 'Operation not permitted')
class Leader:
    pid = 1
    def wait(self, timeout):
        if sys.argv[2] == 'lives':
            raise subprocess.TimeoutExpired('leader', timeout)
        return 0
shared.signal_group = refused
stop.group_gone = lambda process: True
try:
    stop.stop_command(Leader())
    print('survived')
except PermissionError:
    print('raised')" "$here" "$1" 2>&1
}
expect 'fail fast: a refused signal for a leader that ends is not an error' survived "$(stop_probe ends)"
expect 'fail fast: a refused signal for a live leader is not hidden' raised "$(stop_probe lives)"

# A member that ignores TERM gets KILL, and only after the grace period (bounded: the grace is 0.3 seconds here).
survivor="$("$real_python" -I - "$here" <<'PY' 2>&1
import os, signal, subprocess, sys, time
sys.path.insert(0, sys.argv[1])
import stop_after_failed_cases as stop
import run_with_timeout_retry as shared
shared.KILL_GRACE_SECONDS = 0.3
stop.KILL_GRACE_SECONDS = 0.3
# The leader ends on TERM at once. The child ignores TERM, so only KILL ends it.
process = subprocess.Popen(["bash", "-c", "(trap '' TERM; echo ready; sleep 30) & wait"], stdout=subprocess.PIPE, start_new_session=True)
try:
    assert process.stdout.readline() == b"ready\n"
    began = time.monotonic()
    stop.stop_command(process)
    elapsed = time.monotonic() - began
    for _ in range(40):  # KILL needs a moment to take effect
        try:
            os.killpg(process.pid, 0)
            alive = True
            time.sleep(0.05)
        except (ProcessLookupError, PermissionError):
            alive = False
            break
    print("killed after the grace" if not alive and elapsed >= 0.3 else f"wrong: alive={alive} elapsed={elapsed:.2f}")
finally:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except OSError:
        pass
PY
)"
expect 'fail fast: a member that ignores TERM gets KILL after the grace' 'killed after the grace' "$survivor"

# A refused probe leaves the group unconfirmed, even after the leader ends.
refused="$("$real_python" -I - "$here" <<'PY' 2>&1
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import stop_after_failed_cases as stop
class Leader:
    pid = 1
    returncode = 0
    def poll(self): return 0
    def wait(self, timeout): return 0
def second_pass(group_is_gone):
    calls = []
    def end_group(process):
        calls.append(1)
        if len(calls) == 1:
            raise PermissionError(1, "Operation not permitted")
    stop.end_group = end_group
    stop.group_gone = lambda process: group_is_gone
    stop.stop_command(Leader())
    return len(calls)
print("second pass", second_pass(False), second_pass(True))
import os
def probe(error, returncode):
    leader = Leader()
    leader.returncode = returncode
    def killpg(pid, signum):
        if error is not None:
            raise error
    os.killpg = killpg
    # group_gone is the real function again (second_pass replaced it)
    import importlib
    return importlib.reload(stop).group_gone(leader)
print("probe", probe(PermissionError, None), probe(PermissionError, 0), probe(ProcessLookupError, None), probe(None, 0))
PY
)"
expect 'fail fast: the second pass of the stop and the refused probe' 'second pass 2 1
probe False False True False' "$refused"

# A signal that arrives while the command starts, and a signal that arrives later, both end the command through the stop.
early="$("$real_python" -I - "$here" <<'PY' 2>&1
import os, signal, subprocess, sys
sys.path.insert(0, sys.argv[1])
import stop_after_failed_cases as stop
launch = subprocess.Popen
started = []
def popen(*args, **kwargs):
    process = launch(*args, **kwargs)
    started.append(process)
    os.kill(os.getpid(), signal.SIGTERM)  # the signal arrives before main knows the process
    return process
subprocess.Popen = popen
status = stop.main(["x", "0", "sleep", "5"])
started[0].wait()
print("early signal: status", status, "command ended", started[0].poll() is not None)
PY
)"
expect 'fail fast: a signal while the command starts ends it' 'early signal: status 143 command ended True' "$early"
late="$("$real_python" -I - "$here" <<'PY' 2>&1
import os, signal, sys, threading
sys.path.insert(0, sys.argv[1])
import stop_after_failed_cases as stop
real_end = stop.end_group
calls = []
def end_group(process):
    real_end(process)
    calls.append(1)
    if len(calls) == 1:
        raise PermissionError(1, "Operation not permitted")  # the refusal of a leader that exits right now
stop.end_group = end_group
threading.Timer(0.5, os.kill, (os.getpid(), signal.SIGTERM)).start()
try:
    stop.main(["x", "0", "bash", "-c", "echo go; sleep 5"])
except SystemExit as stopped:
    print("late signal: exit", stopped.code, "end_group calls", len(calls))
PY
)"
expect 'fail fast: a signal later takes the same path as the stop' 'go
late signal: exit 143 end_group calls 1' "$late"

# The wrapper forwards TERM: the command runs in its own process group, so the group of the step does not reach it.
sleeper="$work/term-forward"
rm -rf "$sleeper"; mkdir -p "$sleeper"
"$real_python" -I "$here/stop_after_failed_cases.py" 0 bash -c 'echo $$ > "$0"; exec sleep 30' "$sleeper/pid" > "$sleeper/out" 2>&1 &
forwarder=$!
for _ in $(seq 100); do [[ -s "$sleeper/pid" ]] && break; sleep 0.1; done
[[ -s "$sleeper/pid" ]] || fail 'fail fast: forward: the command did not start'
kill -TERM "$forwarder"
wait "$forwarder"; expect 'fail fast: forward: exit status of the signal' 143 "$?"
if kill -0 "$(cat "$sleeper/pid")" 2>/dev/null; then fail 'fail fast: forward: the command survived the signal'; kill -KILL "$(cat "$sleeper/pid")" 2>/dev/null; fi

# A pass ends a series; a case that fails again in its iteration counts once; 0 and a larger limit never stop the run.
fail_fast_case pass_resets 3 "" < <(case_event testA failed; case_event testB failed; case_event testC passed; case_event testD failed; case_event testE failed)
expect 'pass resets: the exit status of the command' 65 "$status"
lacks 'pass resets: no stop' "$case_dir/stdout" 'UI tests stopped'
fail_fast_case iterations 3 "" < <(case_event testA failed; case_event testA failed; case_event testA failed; case_event testB failed)
expect 'iterations of one case count once' 65 "$status"
fail_fast_case prefixed_pass 3 "" < <(
  case_event testA failed; case_start testB; printf '[ResourcePermit] action=acquire inte'; case_line testB passed
  case_event testC failed; case_event testD failed
)
expect 'a pass with a diagnostic prefix resets the series' 65 "$status"
fail_fast_case suffixed_pass 3 "" < <(
  case_event testA failed; case_event testBefore failed; case_start testB
  printf "Test Case '-[EncryptedMemoriesMobileUITests.MobileLibraryUITests testB]' passed (0.001 seconds).[ResourcePermit] action=acquire inte\n"
  case_event testC failed; case_event testD failed
)
expect 'a pass with a diagnostic suffix resets the series' 65 "$status"
lacks 'a pass with a diagnostic suffix matches its start' "$case_dir/stdout" 'Uncertain UI test evidence'
fail_fast_case quoted_verdict 3 "" < <(
  case_event testA failed; case_event testC failed; case_start testB
  printf "Diagnostic: Test Case '-[MobileLibraryUITests testB]' failed (0.001 seconds).\n"
  printf "Test case 'MobileLibraryUITests.testD()' failed on 'Phone'\n"
  case_line testB passed
)
expect 'a quoted or unmatched verdict does not stop the command' 65 "$status"
fail_fast_case diagnostic 3 "" < <(
  case_event testA failed; case_event testB failed
  printf "Test Case 'diagnostic text' failed (0.001 seconds).\n"
)
expect 'diagnostic text is no test event' 65 "$status"
GITHUB_ACTIONS=true IOS_TEST_EXTRA_XCODEBUILD_ARGS='-retry-tests-on-failure -test-iterations 2' \
  fail_fast_case iteration_verdict 0 "" < <(case_event testRecovered failed; case_event testRecovered passed; \
                                           case_event testFailedTwice failed; case_event testFailedTwice failed)
expect 'failure evidence preserves the command exit' 65 "$status"
contains 'failure evidence is written with fail fast disabled' "$case_dir/stdout" '::error title=UI test case failed::MobileLibraryUITests/testFailedTwice'
lacks 'a recovered iteration is not a failure annotation' "$case_dir/stdout" '::error title=UI test case failed::MobileLibraryUITests/testRecovered'
fail_fast_case off 0 "" < <(case_event testA failed; case_event testB failed; case_event testC failed; case_event testD failed)
expect 'limit 0 never stops' 65 "$status"
lacks 'limit 0: no stop' "$case_dir/stdout" 'UI tests stopped'
new_case bad_limit
printf '0|ok\n' > "$case_dir/script"
run_case UI_TEST_FAIL_FAST_AFTER=many
expect 'a limit that is no number is refused' 64 "$status"; expect 'bad limit: no run' 0 "$(attempts)"

# 4. Other failures are not retried and keep their exit code: a failed test, a timeout, a snapshot stall.
for failure in "Test Case '-[Suite testTwo]' failed (30.1 seconds)." \
    'Timed out after 600.0 seconds while waiting' 'UI snapshot stalled' ''; do
  new_case other
  printf '65|%s\n' "$failure" > "$case_dir/script"
  run_case
  expect "other [$failure]: exit" 65 "$status"; expect "other [$failure]: attempts" 1 "$(attempts)"
done

# 5. A failing second attempt gives the second exit code and keeps everything.
new_case twice
{ printf '65|%s\\n%s\n' "$destination" "$bootstrap_line"; printf '66|%s\n' "$bootstrap_line"; } > "$case_dir/script"
run_case
expect 'twice: exit of the last attempt' 66 "$status"; expect 'twice: attempts (one retry by default)' 2 "$(attempts)"
contains 'twice: summary of the failure' "$case_dir/summary" 'attempt 2 failed with exit code 66 after the retry'
[[ -d "$case_dir/temp/ios-ui-attempt1.xcresult" && -d "$case_dir/temp/ios-ui.xcresult" ]] \
  || fail 'twice: both bundles are kept'

# 6. Text that a test prints inside a line does not count as the runner error.
new_case spoof
printf '65|%s\n' "log: (Early unexpected exit, operation never finished bootstrapping) is text" > "$case_dir/script"
run_case
expect 'spoof: exit' 65 "$status"; expect 'spoof: attempts' 1 "$(attempts)"
new_case spoof_indent
printf '65|%s\n' \
  "prefix Suite-Runner (1) encountered an error (Early unexpected exit, operation never finished bootstrapping" \
  > "$case_dir/script"
run_case
expect 'spoof inside a line: attempts' 1 "$(attempts)"
new_case crashed_runner
{
  printf '65|%s\n' "Suite-Runner (7) encountered an error (The test runner crashed while preparing to run tests: x)"
  printf '0|ok\n'
} > "$case_dir/script"
run_case
expect 'second runner error text: exit' 0 "$status"; expect 'second runner error text: attempts' 2 "$(attempts)"
new_case other_runner_error
printf '65|%s\n' "Suite-Runner (7) encountered an error (Failed to launch the application)" > "$case_dir/script"
run_case
expect 'other runner error: attempts' 1 "$(attempts)"
new_case runner_error_text_later_in_the_line
late_text="Suite-Runner (7) encountered an error (Failed to launch. "
late_text+="(Underlying Error: The test runner crashed while preparing to run tests))"
printf '65|%s\n' "$late_text" > "$case_dir/script"
run_case
expect 'bootstrap text later in the line: attempts' 1 "$(attempts)"
new_case passed_with_the_line
printf '0|%s\n' "$bootstrap_line" > "$case_dir/script"
run_case
expect 'a passing attempt is never repeated: exit' 0 "$status"
expect 'a passing attempt is never repeated: attempts' 1 "$(attempts)"

# 7. A missing or invalid simulator id skips the shutdown and still retries; a failing shutdown still retries.
dashes="$(printf -- '-%.0s' {1..36})"
for destination_line in '' '[ios-tests] scheme: X, destination: platform=iOS Simulator,id=not-a-uuid' \
    "[ios-tests] scheme: X, destination: platform=iOS Simulator,id=$dashes" \
    "[ios-tests] scheme: X, destination: platform=iOS Simulator,id=\$(touch $work/injected)"; do
  new_case no_id
  { printf '65|%s\\n%s\n' "$destination_line" "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
  run_case
  expect "no id [$destination_line]: exit" 0 "$status"; expect "no id [$destination_line]: attempts" 2 "$(attempts)"
  expect "no id [$destination_line]: no shutdown" '' "$(cat "$case_dir/xcrun-calls")"
  [[ ! -e "$work/injected" ]] || fail 'the log text reached a shell'
done
new_case two_destinations
{
  printf '65|%s\\n%s\\n%s\n' "$destination" \
    "[ios-tests] scheme: X, destination: platform=iOS Simulator,id=$other_uuid" "$bootstrap_line"
  printf '0|ok\n'
} > "$case_dir/script"
run_case
expect 'two destination lines: exit' 0 "$status"; expect 'two destination lines: attempts' 2 "$(attempts)"
expect 'two destination lines: the first one wins' "simctl shutdown $uuid" "$(cat "$case_dir/xcrun-calls")"
new_case shutdown_hangs
{ printf '65|%s\\n%s\n' "$destination" "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
started_at=$SECONDS
run_case FAKE_XCRUN_HANG=1 UI_TEST_SIMCTL_SECONDS=1
expect 'hanging shutdown: exit' 0 "$status"; expect 'hanging shutdown: attempts' 2 "$(attempts)"
(( SECONDS - started_at < 20 )) || fail 'hanging shutdown: the wrapper waited for simctl'
new_case bundle_stays
printf '#!/usr/bin/env bash\nexit 1\n' > "$case_dir/bin/mv"; chmod +x "$case_dir/bin/mv"
{ printf '65|%s\n' "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case
expect 'bundle that cannot be kept: exit' 0 "$status"; expect 'bundle that cannot be kept: attempts' 2 "$(attempts)"
contains 'bundle that cannot be kept: said so' "$case_dir/stdout" 'could not be kept; it was removed'
lacks 'bundle that cannot be kept: no false claim' "$case_dir/stdout" 'result bundle and log are kept'
new_case shutdown_fails
{ printf '65|%s\\n%s\n' "$destination" "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case FAKE_XCRUN_STATUS=1
expect 'failing shutdown: exit' 0 "$status"; expect 'failing shutdown: attempts' 2 "$(attempts)"

# 8. The retry count is a variable: none, the default one, and more.
new_case bad_retry_count
printf '65|%s\n' "$bootstrap_line" > "$case_dir/script"
for count in x -1 '' 1.5 '1+1' 08 010; do
  run_case UI_TEST_MAX_RETRIES="$count"
  if [[ -z "$count" ]]; then
    expect 'empty retry count: default of one retry' 2 "$(attempts)"
  else
    expect "retry count [$count]: refused" 64 "$status"; expect "retry count [$count]: nothing ran" 0 "$(attempts)"
  fi
  : > "$case_dir/calls"; rm -rf "$case_dir/temp/ios-ui.xcresult" "$case_dir/temp/ios-ui-attempt1.xcresult"
done
new_case no_retries
printf '65|%s\n' "$bootstrap_line" > "$case_dir/script"
run_case UI_TEST_MAX_RETRIES=0
expect 'no retries: exit' 65 "$status"; expect 'no retries: attempts' 1 "$(attempts)"
new_case three_attempts
{ printf '65|%s\n' "$bootstrap_line"; printf '65|%s\n' "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
run_case UI_TEST_MAX_RETRIES=2
expect 'two retries: exit' 0 "$status"; expect 'two retries: attempts' 3 "$(attempts)"

# 9. Without a result bundle path the wrapper still works.
new_case no_bundle
{ printf '65|%s\n' "$bootstrap_line"; printf '0|ok\n'; } > "$case_dir/script"
sed -i.bak -e 's#^if \[\[ -e "\$IOS_TEST_RESULT_BUNDLE_PATH" \]\].*##' \
  -e 's#^mkdir -p "\$IOS_TEST_RESULT_BUNDLE_PATH"##' "$case_dir/fake-tests" && rm "$case_dir/fake-tests.bak"
env PATH="$case_dir/bin:$PATH" RUNNER_TEMP="$case_dir/temp" bash "$wrapper" "$case_dir/fake-tests" \
  > "$case_dir/stdout" 2>&1
expect 'no bundle path: exit' 0 "$?"; expect 'no bundle path: attempts' 2 "$(attempts)"

# 10. The runner state never fails and never prints a user path, host name or account name.
host_names=("$(hostname 2>/dev/null)" "$(hostname -s 2>/dev/null)" "$(scutil --get ComputerName 2>/dev/null)")
fake_account="zz-state-account"
fake_home="/Us""ers/$fake_account"
state_output="$(HOME="$fake_home" bash "$state" start)"; state_status=$?
expect 'state: exit' 0 "$state_status"
printf '%s\n' "$state_output" > "$work/state-output"
contains 'state: label' "$work/state-output" '== runner state (start) =='
lacks 'state: no /Users/ path' "$work/state-output" '/Users/'
lacks 'state: no /home/ path' "$work/state-output" '/home/'
lacks 'state: no account name of the home folder' "$work/state-output" "$fake_account"
for name in "${host_names[@]}" "$(id -un)" "${HOME##*/}"; do
  # "runner" is the public account name of hosted runners.
  if [[ -n "$name" && ${#name} -gt 2 && "$name" != runner ]]; then
    lacks "state: no name [$name]" "$work/state-output" "$name"
  fi
done
# Crash reports are counted by name, on the host and in a simulator, in a home folder without any other content.
crash_home="$work/crash-home"
simulator_reports="$crash_home/Library/Developer/CoreSimulator/Devices/$uuid/data/Library/Logs/CrashReporter"
mkdir -p "$crash_home/Library/Logs/DiagnosticReports" "$simulator_reports"
: > "$crash_home/Library/Logs/DiagnosticReports/Suite-Runner-2026-10-14-120000.ips"
: > "$simulator_reports/SpringBoard-2026-10-14-120001.ips"
crash_output="$(HOME="$crash_home" bash "$state" crash)"
printf '%s\n' "$crash_output" > "$work/crash-output"
contains 'state: host crash report counted' "$work/crash-output" 'crash reports on the host: 1'
contains 'state: simulator crash report counted' "$work/crash-output" 'crash reports in the simulators: 1'
contains 'state: host crash report named' "$work/crash-output" 'Suite-Runner'
contains 'state: simulator crash report named' "$work/crash-output" 'SpringBoard'
lacks 'state: no path of the crash report' "$work/crash-output" "$crash_home"
# The report counts the booted simulators and does not name them.
new_case state_names
# 11. On the self-hosted runner the busiest processes are those of the runner account only; a hosted runner lists all.
cat > "$case_dir/bin/ps" <<'EOF2'
#!/usr/bin/env bash
if [[ "$1" == -U ]]; then echo "10.0 /bin/zz-own-process"; else printf '%s\n' "50.0 /Applications/Zz Other Account App" "10.0 /bin/zz-own-process"; fi
EOF2
chmod +x "$case_dir/bin/ps"
env PATH="$case_dir/bin:$PATH" RUNNER_ENVIRONMENT=self-hosted bash "$state" scope > "$work/scope-self-hosted"
lacks 'self-hosted: no process of another account' "$work/scope-self-hosted" 'Zz Other Account App'
contains 'self-hosted: own processes listed' "$work/scope-self-hosted" 'zz-own-process'
env PATH="$case_dir/bin:$PATH" RUNNER_ENVIRONMENT=github-hosted bash "$state" scope > "$work/scope-hosted"
contains 'hosted: every process listed' "$work/scope-hosted" 'Zz Other Account App'
rm -f "$case_dir/bin/ps"

names_output="$(env PATH="$case_dir/bin:$PATH" bash "$state" names)"
printf '%s\n' "$names_output" | grep -q 'booted simulators: 1' || fail 'state: one booted simulator counted'
printf '%s\n' "$names_output" | grep -q 'Test Phone' && fail 'state: a simulator name was printed'
# A hanging simctl does not hold the report.
new_case state_hang
started_at=$SECONDS
hang_output="$(env PATH="$case_dir/bin:$PATH" FAKE_XCRUN_HANG=1 RUNNER_STATE_SIMCTL_SECONDS=1 \
  bash "$state" hang)"
hang_status=$?
expect 'state with a hanging simctl: exit' 0 "$hang_status"
(( SECONDS - started_at < 20 )) || fail 'state with a hanging simctl: the report waited for simctl'
printf '%s\n' "$hang_output" | grep -q 'booted simulators: 0' || fail 'state with a hanging simctl: no simulator count'
bare="$(env PATH=/nonexistent /bin/bash "$state" empty)"; bare_status=$?
expect 'state without any tool: exit' 0 "$bare_status"
printf '%s\n' "$bare" | grep -q '== runner state (empty) ==' || fail 'state without any tool: label'
summary_file="$work/state-summary"; : > "$summary_file"
GITHUB_STEP_SUMMARY="$summary_file" bash "$state" end > /dev/null
contains 'state: summary' "$summary_file" '== runner state (end) =='
GITHUB_STEP_SUMMARY=/nonexistent/summary bash "$state" end > /dev/null 2>&1
expect 'state with an unwritable summary: exit' 0 "$?"

# 11. The sampler prints one line of the runner state while a command runs, for the job that loses its runner (#1694).
# A line that reaches the streamed log before the runner dies is the only record of that moment.
sampler="$here/run_with_runner_samples.sh"
new_case sample
sample_output="$(GITHUB_STEP_SUMMARY="$work/sample-summary" bash "$state" sample)"; sample_status=$?
expect 'sample: exit' 0 "$sample_status"
printf '%s\n' "$sample_output" > "$work/sample-output"
expect 'sample: one line' 1 "$(wc -l < "$work/sample-output" | tr -d ' ')"
contains 'sample: prefix' "$work/sample-output" '[runner-sample] '
contains 'sample: load' "$work/sample-output" 'load='
contains 'sample: free disk' "$work/sample-output" 'disk_free='
lacks 'sample: names only, no path' "$work/sample-output" '/'
[[ ! -e "$work/sample-summary" ]] || fail 'sample: a sample must not write the step summary'
bare_sample="$(env PATH=/nonexistent /bin/bash "$state" sample)"; bare_sample_status=$?
expect 'sample without any tool: exit' 0 "$bare_sample_status"
printf '%s\n' "$bare_sample" | grep -q -F '[runner-sample] ' || fail 'sample without any tool: prefix'

# Control the clock. A real sample can take longer than the old three-second test command.
# The command receives each interval on fd 8 and advances it on fd 9. The deadlines only bound a broken wrapper.
new_case sampler_clock
cp "$sampler" "$state" "$case_dir/"
mkfifo "$case_dir/events" "$case_dir/ticks"
cat > "$case_dir/bin/sleep" <<'EOF2'
#!/bin/bash
trap 'echo stopped >&8; exit 0' TERM
echo "wait $1" >&8
read -r -t 30 tick <&9 || echo timeout >&8
EOF2
chmod +x "$case_dir/bin/sleep"

check_sampler() { # command status, interval, number of waits, sample lines, optional wait inside a sample
  local code=$1 interval=$2 waits=$3 samples=$4 expected=${5:-$2} event
  exec 8<>"$case_dir/events" 9<>"$case_dir/ticks"
  PATH="$case_dir/bin:$PATH" RUNNER_SAMPLE_SECONDS="$interval" bash "$case_dir/run_with_runner_samples.sh" bash -c '
    echo command-output
    for ((i=1; i<=$3; i++)); do
      read -r -t 30 event <&8 && [[ "$event" == "wait $2" ]] || exit 90
      if (( i < $3 )); then echo tick >&9; fi
    done
    exit "$1"
  ' command "$code" "$expected" "$waits" > "$case_dir/sampled"
  expect "sampler: command status ($code)" "$code" "$?"
  read -r -t 30 event <&8 || event=timeout
  expect "sampler: stop the waiting child when the command ends ($code)" stopped "$event"
  exec 8>&- 9>&-
  contains "sampler: command output ($code)" "$case_dir/sampled" 'command-output'
  expect "sampler: sample count ($code)" "$samples" "$(grep -c -F '[runner-sample] ' "$case_dir/sampled")"
}
for code in 0 7 127; do check_sampler "$code" 1 2 2; done
check_sampler 0 30 1 1
RUNNER_SAMPLE_SECONDS=1 bash "$sampler" /nonexistent/command > /dev/null 2>&1
expect 'sampler: a missing command gives 127' 127 "$?"

# A sampler that fails or hangs never changes the result of the step.
printf '#!/bin/bash\nexit 3\n' > "$case_dir/runner_state.sh"
check_sampler 5 1 1 0
check_sampler 0 1 1 0
printf '#!/bin/bash\nexec sleep blocked\n' > "$case_dir/runner_state.sh"
check_sampler 5 30 1 0 blocked

expect 'the real step summary was not written' "$real_summary_size" "$(file_size "$real_summary")"
expect 'the real step output was not written' "$real_output_size" "$(file_size "$real_output")"

if [[ $failures -gt 0 ]]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "run_ui_tests_with_retry tests passed"
