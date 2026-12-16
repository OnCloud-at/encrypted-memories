#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
source "$ROOT/scripts/build-paths.sh"
if [[ -n "${ENCRYPTED_MEMORIES_TEST_BUILD_ROOT:-}" ]]; then
  PHOTOS_SCRATCH="$ENCRYPTED_MEMORIES_TEST_BUILD_ROOT/EncryptedMemoriesKit"
  SDK_SCRATCH="$ENCRYPTED_MEMORIES_TEST_BUILD_ROOT/sdk-swift"
else
  PHOTOS_SCRATCH="$ENCRYPTED_MEMORIES_SPM_SCRATCH"
  SDK_SCRATCH="$ENCRYPTED_MEMORIES_SDK_SCRATCH"
fi
export DEVELOPER_DIR

# ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=1 skips the vendored sdk-swift pass for quick local iterations. It is opt-in and
# local only: CI refuses it, and the gate before review runs without it. Any other non-empty value is an error.
skip_sdk_tests=0
case "${ENCRYPTED_MEMORIES_SKIP_SDK_TESTS:-}" in
  "") ;;
  1)
    if [[ -n "${CI:-}" || -n "${GITHUB_ACTIONS:-}" ]]; then
      echo "[tests] ENCRYPTED_MEMORIES_SKIP_SDK_TESTS is for local runs only; CI always runs the vendored sdk-swift tests." >&2
      exit 64
    fi
    skip_sdk_tests=1
    ;;
  *)
    echo "[tests] ENCRYPTED_MEMORIES_SKIP_SDK_TESTS must be unset, empty or 1." >&2
    exit 64
    ;;
esac

# ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS=1 lets a package test that failed pass on one retry. The hosted workflow sets it; a
# local run keeps it off, so that a flaky test stays visible to the person who runs the gate. Any other non-empty value
# except 0 is an error.
retry_failed_tests=0
case "${ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS:-}" in
  ""|0) ;;
  1) retry_failed_tests=1 ;;
  *)
    echo "[tests] ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS must be unset, empty, 0 or 1." >&2
    exit 64
    ;;
esac

encryptedmemories_acquire_build_lock "verify-tests"

# Runs one phase between a start and an end line that carry the elapsed seconds, so a log shows where the time goes.
# The end line also appears when the phase fails; the phase's exit status then ends the script as before.
run_phase() {
  local name="$1" began="$SECONDS" status=0
  shift
  echo "[tests] start: $name"
  "$@" || status=$?
  echo "[tests] end: $name after $((SECONDS - began)) s (exit $status)"
  return "$status"
}

# Runs `swift test` for one package: run_swift_tests <label> <package path> <scratch path>.
# On Xcode 27.1 and 27.3 a passing in-process repetition can leave SwiftPM at exit 1.
# Select failed tests once in a new process. Verify the selected identities even when SwiftPM returns 0.
run_swift_tests() {
  local label="$1" package="$2" scratch="$3" status=0 filter=""
  local -a results
  # Every call below names --force-resolved-versions itself: ProjectHygieneTests pins that every swift test call of this
  # script uses only the pinned package versions, and it reads the text of the call, not an array.
  local paths=(--package-path "$package" --scratch-path "$scratch" --cache-path "$ENCRYPTED_MEMORIES_SWIFTPM_CACHE")
  if [[ "$retry_failed_tests" != 1 ]]; then
    xcrun swift test "${paths[@]}" --force-resolved-versions --no-parallel
    return
  fi
  local logs="$ENCRYPTED_MEMORIES_BUILD_ROOT/TestLogs.noindex" helper="$ROOT/.github/scripts/package_test_retry.py"
  local first="$logs/$label.log" retry="$logs/$label-retry.log"
  local events=(--event-stream-version 6.4.0 --event-stream-output-path)
  mkdir -p "$logs" || return 1
  rm -f "$retry" "$first.jsonl" "$retry.jsonl" || return 1
  if ! xcrun swift test "${paths[@]}" --force-resolved-versions --no-parallel "${events[@]}" "$first.jsonl" 2>&1 | tee "$first"; then
    results=("${PIPESTATUS[@]}")
    if [[ "${results[1]}" != 0 ]]; then
      echo "[tests] not retried: the first log is incomplete" >&2
      return "${results[1]}"
    fi
    status="${results[0]}"
    if [[ "$status" != 1 ]]; then
      echo "[tests] not retried: swift test exited with $status" >&2
      return "$status"
    fi
  fi
  if [[ "$status" != 0 ]] && filter="$(python3 "$helper" filter "$first")" && [[ -n "$filter" ]]; then
    echo "[tests] $label: the failed tests run once more: $filter"
    if xcrun swift test "${paths[@]}" --force-resolved-versions --no-parallel "${events[@]}" "$retry.jsonl" --skip-build --filter "$filter" 2>&1 | tee "$retry"; then
      python3 "$helper" verify "$first" "$retry" && status=0 || status=$?
    else
      status=$?
    fi
  fi
  python3 "$helper" report "$label" "$first" "$retry" || true
  return "$status"
}

if [[ ! -f "$ROOT/Vendor/sdk-swift/Package.swift" ]]; then
  echo "[tests] Vendor/sdk-swift is missing; restore the pinned checkout before testing." >&2
  exit 66
fi

run_phase "Apple Vision SDK surface" python3 "$ROOT/scripts/verify-apple-vision-sdk-surface.py"

run_phase "upgrade fixture release catalog" python3 "$ROOT/scripts/tests/test_upgrade_fixture_corpus.py"

run_phase "EncryptedMemoriesKit" run_swift_tests EncryptedMemoriesKit "$ROOT/Packages/EncryptedMemoriesKit" "$PHOTOS_SCRATCH"

# sdk-swift is a local path dependency, so SwiftPM does not execute its own test target while
# testing EncryptedMemoriesKit. Keep a separate invocation in the canonical gate or those tests vanish.
if [[ "$skip_sdk_tests" == 1 ]]; then
  echo "[tests] skipped: vendored sdk-swift (ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=1, local run only)"
else
  run_phase "vendored sdk-swift" run_swift_tests sdk-swift "$ROOT/Vendor/sdk-swift" "$SDK_SCRATCH"
fi

if [[ "$skip_sdk_tests" == 1 ]]; then
  echo "[tests] package suites passed; vendored sdk-swift NOT run"
else
  echo "[tests] all package suites passed"
fi
echo "[tests] total: $SECONDS s"
