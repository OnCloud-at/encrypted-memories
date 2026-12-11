#!/usr/bin/env bash
# Mask the identifiers of the self-hosted runner's Mac in the job log (#1773). The log of this public repository must never
# show the serial number, the hardware UUID, the provisioning UDID (xcodebuild prints it in a list of destinations), the
# computer name, the local network name or the name of another account of the Mac. Prints only workflow commands; it never fails.
set -uo pipefail

mask() {
  [[ -n "$1" ]] && printf '::add-mask::%s\n' "$1"
  return 0
}

while IFS= read -r value; do
  mask "$value"
done < <(system_profiler SPHardwareDataType 2>/dev/null | awk -F': ' '/Serial Number|Hardware UUID|Provisioning UDID/ {print $2}')

mask "$(scutil --get ComputerName 2>/dev/null)"
mask "$(scutil --get LocalHostName 2>/dev/null)"

own="$(id -un)"
while read -r name uid; do
  [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 500 && "$name" != "$own" ]] && mask "$name"
done < <(dscl . -list /Users UniqueID 2>/dev/null)
exit 0
