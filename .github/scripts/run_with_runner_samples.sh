#!/bin/bash
# Run a command and print one line of the runner state to the log every RUNNER_SAMPLE_SECONDS (default 30) while it runs.
# A hosted runner can lose contact with GitHub in the middle of the iOS build and stream nothing more (#1694); the last
# sample that reaches the log then shows the memory, the load and the largest processes just before it.
# The exit status of the command is the exit status of this script. The sampler never fails the step and ends with the
# command. The sampler must run in the step of the command: output of a process that outlives its step is not logged.
# Usage: run_with_runner_samples.sh <command> [argument...]

interval="${RUNNER_SAMPLE_SECONDS:-30}"
[[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=30
state_script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/runner_state.sh"

# Each pass waits for its child, so that the end signal reaches the loop at once and stops the child with it.
sample_loop() {
  local child=""
  trap 'kill "$child" 2>/dev/null; exit 0' TERM
  while true; do
    bash "$state_script" sample 2>/dev/null &
    child=$!
    wait "$child"
    sleep "$interval" < /dev/null > /dev/null 2>&1 &
    child=$!
    wait "$child"
  done
}

sample_loop &
sampler=$!
stop_sampler() {
  kill "$sampler" 2>/dev/null
  wait "$sampler" 2>/dev/null
  return 0
}
trap stop_sampler EXIT

"$@"
status=$?
stop_sampler
exit "$status"
