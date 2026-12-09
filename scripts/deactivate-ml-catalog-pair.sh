#!/bin/bash
# Removes the active catalog pointer, so apps without an accepted pair read the root catalog-v1 again.
# Usage: deactivate-ml-catalog-pair.sh CATALOG_ROOT_URL BUCKET EXPECTED_ROOT_CATALOG_V1_SHA256
# It deletes only active-pair.json. The root catalog-v1, the root V2 mirrors and every history object stay.
# The root catalog-v1.json must already have the expected SHA-256 before the delete: when it does not,
# the script deletes nothing and fails. Afterwards it requires HTTP 404 for the pointer and the expected
# SHA-256 for the root catalog-v1.json again.
set -euo pipefail
set +x

catalog_root=${1:?catalog root URL}
bucket=${2:?bucket}
expected_root_v1=${3:?expected root catalog-v1 SHA-256}
script_dir=$(cd "$(dirname "$0")" && pwd)
r2_request=${R2_REQUEST:-$script_dir/r2_request.py}
attempts=${DEACTIVATE_ATTEMPTS:-12}
pause=${DEACTIVATE_PAUSE_SECONDS:-10}

[[ "$catalog_root" == https://*/ ]] || { echo "CATALOG_ROOT_URL must be an HTTPS URL that ends with /" >&2; exit 64; }
[[ ${#expected_root_v1} == 64 && "$expected_root_v1" != *[^0-9a-f]* ]] || {
  echo "EXPECTED_ROOT_CATALOG_V1_SHA256 must be 64 lowercase hexadecimal characters" >&2
  exit 64
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Prints the HTTP status and writes the body to $2. A query string skips the CDN cache.
fetch() {
  curl --silent --show-error --location --output "$2" --write-out '%{http_code}' \
    "$catalog_root$1?deactivate=${GITHUB_RUN_ID:-local}-$3"
}

# The delete must not leave apps without an accepted pair on a changed root catalog, so the root
# catalog-v1.json proves its SHA-256 before anything is removed.
root_status=$(fetch catalog-v1.json "$work/catalog-v1-before.json" root-before)
[[ "$root_status" == 200 ]] || { echo "Root catalog-v1.json returned HTTP $root_status" >&2; exit 1; }
actual_root_v1=$(shasum -a 256 "$work/catalog-v1-before.json" | awk '{print $1}')
[[ "$actual_root_v1" == "$expected_root_v1" ]] || {
  echo "Root catalog-v1.json has SHA-256 $actual_root_v1, expected $expected_root_v1" >&2
  exit 1
}

pointer_status=$(fetch active-pair.json "$work/active-pair.json" before)
case "$pointer_status" in
  200)
    pair=$(jq -r '.payload.pairID // "unknown"' "$work/active-pair.json" 2>/dev/null || echo unknown)
    echo "Removing the active pointer of pair $pair"
    python3 "$r2_request" DELETE "$bucket" active-pair.json /dev/null 0 0
    ;;
  404) echo "No active pointer exists; nothing to remove" ;;
  *) echo "Active pointer returned unexpected HTTP status: $pointer_status" >&2; exit 1 ;;
esac

removed=false
for attempt in $(seq 1 "$attempts"); do
  if [[ "$(fetch active-pair.json "$work/check" "$attempt")" == 404 ]]; then
    removed=true
    break
  fi
  sleep "$pause"
done
[[ "$removed" == true ]] || { echo "The public active-pair.json still answers after the removal" >&2; exit 1; }

root_status=$(fetch catalog-v1.json "$work/catalog-v1.json" root)
[[ "$root_status" == 200 ]] || { echo "Root catalog-v1.json returned HTTP $root_status" >&2; exit 1; }
actual_root_v1=$(shasum -a 256 "$work/catalog-v1.json" | awk '{print $1}')
[[ "$actual_root_v1" == "$expected_root_v1" ]] || {
  echo "Root catalog-v1.json has SHA-256 $actual_root_v1, expected $expected_root_v1" >&2
  exit 1
}
echo "active-pair.json returns 404; root catalog-v1.json has the expected SHA-256 $expected_root_v1"
