#!/usr/bin/env bash
# Run the iOS UI tests, and run them once more when the XCTest runner failed to bootstrap before any test case started.
# Usage: run_ui_tests_with_retry.sh <command> [arguments...]
# A failed test, a wait that ran out of time and any other failure are never retried.
# The command ends after UI_TEST_FAIL_FAST_AFTER (default 8) different failed test cases in a row, with exit status 123
# (stop_after_failed_cases.py). A broad regression then ends in minutes with the names of the failed cases and not after the
# whole suite. 0 turns this off. Waits and retries of the tests do not change.
set -uo pipefail

# How often the command may be repeated. A later change of the policy is this line.
max_retries="${UI_TEST_MAX_RETRIES:-1}"
if [[ ! "$max_retries" =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "UI_TEST_MAX_RETRIES must be a whole number." >&2
  exit 64
fi
# After this many different failed test cases in a row (no passed case in between) the run ends. 0 never ends it.
fail_fast_after="${UI_TEST_FAIL_FAST_AFTER:-8}"
if [[ ! "$fail_fast_after" =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "UI_TEST_FAIL_FAST_AFTER must be a whole number." >&2
  exit 64
fi
if [[ $# -eq 0 ]]; then
  echo "Usage: run_ui_tests_with_retry.sh <command> [arguments...]" >&2
  exit 64
fi
# simctl can hang on a runner in the state that caused the failure; the shutdown never holds the job for longer.
shutdown_seconds="${UI_TEST_SIMCTL_SECONDS:-60}"
bundle="${IOS_TEST_RESULT_BUNDLE_PATH:-}"
logs="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"

# Match xcodebuild's runner error at the start of the line, never text inside another diagnostic.
runner_error='^[[:space:]]*[A-Za-z0-9_.-]+-Runner \([0-9]+\) encountered an error \('
bootstrap_texts='(Early unexpected exit, operation never finished bootstrapping'
bootstrap_texts+='|The test runner crashed while preparing to run tests)'
# There is no PID when SpringBoard refuses to start the runner. Do not retry a refusal for the app itself.
busy='^[[:space:]]*EncryptedMemoriesMobileUITests-Runner encountered an error \(Failed to install or launch the test runner\. '
busy+='\(Underlying Error: Simulator device failed to launch at\.oncloud\.encryptedmemories\.uitests\.xctrunner\. '
busy+='The request was denied by service delegate \(SBMainWorkspace\) for reason: Busy \("Application failed preflight checks"\)\.'
runner_failed_to_bootstrap() {
  local log="$1" matched
  matched="$(LC_ALL=C grep -aE "${runner_error}${bootstrap_texts}|$busy" "$log")" || return 1
  # Serial and parallel XCTest output differ. A recorded result also proves that a case ran.
  # Only exit 1 confirms no match. A read error must keep the original failure.
  LC_ALL=C grep -aqE "Test [Cc]ase '|error: -\[" "$log"
  [[ $? == 1 ]] || return 1
  # A runner that never started may have left no bundle. An existing bundle must support the log.
  if [[ -n "$bundle" && ( -e "$bundle" || -L "$bundle" ) ]]; then
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/nightly_ui_evidence.py" --check-bootstrap "$bundle" <<< "$matched"
  fi
}

# The simulator that attempt 1 used: the destination line of the test script. No valid id means no shutdown.
simulator_id() {
  sed -n -E 's/.*destination: platform=iOS Simulator,id=([0-9A-Fa-f-]{36}).*/\1/p' "$1" | head -1
}

summary() {
  printf '%s\n' "$1"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

attempt=1
retried=false
while true; do
  log="$logs/ios-ui-attempt$attempt.log"
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/stop_after_failed_cases.py" "$fail_fast_after" "$@" 2>&1 | tee "$log"
  statuses=("${PIPESTATUS[@]}")
  status=${statuses[0]}
  # Include case retries inside a successful xcodebuild run. The result bundle remains authoritative.
  if [[ ${statuses[1]} -eq 0 ]] && LC_ALL=C grep -aqE "^Test Case '.*' (passed|failed) \(" "$log"; then
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/report_test_durations.py" "$log" --label "iOS UI attempt $attempt" --ui ||
      echo "UI timing report unavailable for attempt $attempt."
  fi
  if [[ $status -ne 65 || ${statuses[1]} -ne 0 ]] || (( attempt > max_retries )) || ! runner_failed_to_bootstrap "$log"; then
    break
  fi
  retried=true
  # Written before the next attempt starts: a timeout or a cancel during that attempt still uploads the first one.
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'retried=true\n' >> "$GITHUB_OUTPUT"
  fi
  reason="the XCTest runner bootstrap failure before any test case started"
  kept="Its log is kept."
  if [[ -n "$bundle" && -e "$bundle" ]]; then
    if mv "$bundle" "${bundle%.xcresult}-attempt$attempt.xcresult"; then
      kept="Its result bundle and log are kept."
    else
      # A leftover bundle would make xcodebuild fail the next attempt at once.
      if rm -rf "$bundle"; then
        echo "The result bundle of attempt $attempt could not be kept; it was removed."
      else
        echo "The result bundle of attempt $attempt could neither be kept nor be removed."
      fi
    fi
  fi
  summary "UI tests: attempt $attempt ended with $reason; retrying once more."
  echo "::warning title=iOS UI tests were retried::Attempt $attempt ended with $reason. $kept"
  id="$(simulator_id "$log")"
  if [[ "$id" =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]]; then
    perl -e 'alarm shift; exec @ARGV' "$shutdown_seconds" xcrun simctl shutdown "$id" >/dev/null 2>&1 \
      || echo "The simulator could not be shut down; the retry starts anyway."
  else
    echo "The log names no valid simulator id; the simulator stays as it is."
  fi
  attempt=$((attempt + 1))
done

if [[ "$retried" == true ]]; then
  if [[ $status -eq 0 ]]; then
    summary "UI tests: attempt $attempt passed after the retry."
  else
    summary "UI tests: attempt $attempt failed with exit code $status after the retry."
  fi
fi
exit "$status"
