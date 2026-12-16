#!/usr/bin/env python3
"""Choose one device from simctl's available devices. Print its UDID for the test command."""
import json
from pathlib import Path
import re
import sys

IOS_RUNTIME_PREFIX = "com.apple.CoreSimulator.SimRuntime.iOS-"


def version_key(version):
    """Compare numeric iOS versions including the optional patch before comparing builds."""
    match = re.fullmatch(r"([0-9]+)\.([0-9]+)(?:\.([0-9]+))?", str(version))
    return tuple(map(int, match.groups("0"))) if match else None


def build_key(build):
    """Compare build versions by their number and letter groups, so 24B10 sorts above 24B5."""
    return tuple((0, int(part)) if part.isdigit() else (1, part) for part in re.findall(r"\d+|[A-Za-z]+", build))


def iphone_rank(name):
    # Preserve the model preference within an iOS release.
    preferred = ("iPhone 17 Pro", "iPhone 17 Pro Max", "iPhone 17")
    model = re.search(r"\d+", name)
    return (len(preferred) - preferred.index(name) if name in preferred else 0,
            int(model.group()) if model else 0, "Pro" in name, "Max" in name, name)


def select_device(devices, name, requested_os):
    """Return the chosen version and UDID, or None if no device matches."""
    if name:
        # Diagnostics can request a version outside the automatic selection.
        requested = () if requested_os == "latest" else tuple(map(int, requested_os.split(".")))
    else:
        config = json.loads(Path(__file__).with_name("release_upgrade_config.json").read_text())
        floors = {int(row["os"]): version_key(row["runtime_version"]) for row in config["configurations"]
                  if row["platform"] == "iOS" and row["device"] == "iPhone"}

    best = None
    for runtime, rows in devices.items():
        if not runtime.startswith(IOS_RUNTIME_PREFIX):
            continue
        release = runtime[len(IOS_RUNTIME_PREFIX):].replace("-", ".")
        version = version_key(release)
        if not version:
            continue
        if name:
            if version[:len(requested)] != requested:
                continue
        elif version[0] not in floors or version < floors[version[0]]:
            continue

        for device in rows:
            if device.get("isAvailable") is not True or not device.get("udid"):
                continue
            model = device["name"]
            if name:
                if model != name:
                    continue
            else:
                # The display name can change. Prefer the device type when the inventory includes it.
                device_type = device.get("deviceTypeIdentifier")
                if device_type:
                    model = device_type.rsplit(".", 1)[-1].replace("-", " ")
                if not model.startswith("iPhone ") or model.startswith("iPhone Duo"):
                    continue
            rank = (version, iphone_rank(model), device["udid"])
            if best is None or rank > best[0]:
                best = (rank, release, device["udid"])
    return best[1:] if best else None


if __name__ == "__main__":
    choice = select_device(json.load(sys.stdin)["devices"], *sys.argv[1:])
    if choice:
        release, udid = choice
        print(f"[ios-tests] selected iOS {release}", file=sys.stderr)
        print(udid)
