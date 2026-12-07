#!/bin/bash
# Run a test command, copy its output (stdout and stderr) to a log file, and keep its exit status.
# The duration report reads this log after the tests. The tests themselves run as before.
# Usage: capture_test_log.sh <log file> <command> [argument...]
if [[ $# -lt 2 ]]; then
  echo "usage: capture_test_log.sh <log file> <command> [argument...]" >&2
  exit 64
fi
log="$1"
shift
"$@" 2>&1 | tee "$log"
exit "${PIPESTATUS[0]}"
