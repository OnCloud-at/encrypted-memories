#!/usr/bin/env bash
# Tests of mask_machine_identifiers.sh with fake system tools.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

mkdir -p "$work/bin"
cat > "$work/bin/system_profiler" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "Hardware:" "      Serial Number (system): ZZSERIAL01" "      Hardware UUID: 0A1B2C3D-0000-0000-0000-000000000001" \
  "      Provisioning UDID: 00006000-000A000000000001" "      Chip: Apple M2 Max"
EOF
cat > "$work/bin/scutil" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "--get ComputerName" ]] && echo "Zz Owner Mac"
[[ "$*" == "--get LocalHostName" ]] && echo "Zz-Owner-Net"
exit 0
EOF
cat > "$work/bin/dscl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "_spotlight 89" "root 0" "zz-owner 501" "$(id -un) 502"
EOF
chmod +x "$work/bin/"*

out="$(PATH="$work/bin:$PATH" bash "$here/mask_machine_identifiers.sh")"; status=$?
[[ "$status" == 0 ]] || fail "exit $status"
for value in ZZSERIAL01 0A1B2C3D-0000-0000-0000-000000000001 00006000-000A000000000001 "Zz Owner Mac" Zz-Owner-Net zz-owner; do
  grep -q -x -F -- "::add-mask::$value" <<< "$out" || fail "not masked: $value"
done
for value in "$(id -un)" root _spotlight "Apple M2 Max"; do
  grep -q -x -F -- "::add-mask::$value" <<< "$out" && fail "masked by mistake: $value"
done
[[ "$(grep -c -v '^::add-mask::' <<< "$out")" == 0 ]] || fail "printed more than mask commands"

# Without the tools the script prints nothing and still succeeds.
rm -f -- "${work:?}/bin/"*
for tool in system_profiler scutil dscl; do printf '#!/usr/bin/env bash\nexit 1\n' > "$work/bin/$tool"; chmod +x "$work/bin/$tool"; done
out="$(PATH="$work/bin:$PATH" bash "$here/mask_machine_identifiers.sh")"; status=$?
[[ "$status" == 0 && -z "$out" ]] || fail "failing tools: exit $status, output [$out]"

if (( failures > 0 )); then echo "$failures failures" >&2; exit 1; fi
echo "mask_machine_identifiers tests passed"
