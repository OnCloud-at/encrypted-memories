#!/usr/bin/env bash
# Verify the reviewed hosted toolchain before dependencies or upgrade caches are used.
# The Xcode version must equal the reviewed version: another version is a real change of the toolchain. The Xcode build
# is recorded and compared, but a different build of the same version only warns. The hosted image replaces the build
# of an Xcode version without notice, and a changed build number is no defect of the code (#1773).
set -euo pipefail
source .github/scripts/release_failure.sh
# The reviewed pins are the defaults of the prepare-apple-build action. The caller passes them; this script has none.
[[ -n "${EXPECTED_XCODE_VERSION:-}" && -n "${EXPECTED_XCODE_BUILD:-}" ]] || release_fail toolchain \
  "EXPECTED_XCODE_VERSION or EXPECTED_XCODE_BUILD is missing or empty." \
  "Pass both reviewed pins from the xcode-version and xcode-build inputs of .github/actions/prepare-apple-build."
expected_version="$EXPECTED_XCODE_VERSION"
expected_build="$EXPECTED_XCODE_BUILD"
[[ -n "${DEVELOPER_DIR:-}" && -d "$DEVELOPER_DIR" ]] || release_fail toolchain \
  "The selected Xcode developer directory is missing." \
  "Select the reviewed Xcode installation from the hosted image inventory."
if ! xcode_output="$(xcodebuild -version)"; then
  printf '%s\n' "$xcode_output"
  release_fail toolchain "xcodebuild -version failed for the selected Xcode." \
    "Check the selected Xcode installation on the hosted image."
fi
printf 'DEVELOPER_DIR=%s\n%s\n' "$DEVELOPER_DIR" "$xcode_output"
xcode_version="$(awk '/^Xcode / { print $2; exit }' <<< "$xcode_output")"
xcode_build="$(awk '/^Build version / { print $3; exit }' <<< "$xcode_output")"
[[ "$xcode_version" == "$expected_version" ]] || release_fail toolchain \
  "The runner uses Xcode '${xcode_version:-unknown}'; expected Xcode '$expected_version'." \
  "Select the reviewed version, or update the pin in a reviewed change."
if [[ "$xcode_build" != "$expected_build" ]]; then
  message="The runner uses build '${xcode_build:-unknown}' of Xcode $xcode_version; the reviewed build is '$expected_build'. The job goes on."
  echo "::warning title=Xcode build differs from the reviewed build::$message"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n\n' "$message" >> "$GITHUB_STEP_SUMMARY"
  fi
fi
