#!/usr/bin/env python3
"""Create an iPhone Duo simulator for an iOS 27 runtime of the pinned Xcode and print its UDID.

Usage: create_duo_simulator.py --name <simulator name>

The script uses the newest available iOS 27 runtime of version 27.1 or newer that supports the iPhone Duo device type, in
its newest build. A newer minor version or another build of a version never changes the result into a failure: the
hosted image replaces runtimes and builds at any time. The script prints nothing and exits 0 when the runner has no such
runtime. The caller decides whether that is a failure: the pull-request Duo job gives advice and skips, the nightly job
fails. A failed `simctl` call exits non-zero. Another major version comes with a new Xcode pin and a new constant here.
Both Duo workflows call this script, so the runtime choice exists once.
"""
import argparse
import json
import re
import subprocess
import sys

DEVICE_TYPE = "iPhone Duo"
RUNTIME_MAJOR = 27
RUNTIME_FLOOR = (27, 1)


def simctl(*args):
    return subprocess.run(["xcrun", "simctl", *args], check=True, capture_output=True, text=True).stdout


def version_key(version):
    """(major, minor) of an iOS version such as 27.2 or 27.1.2, None for any other text."""
    match = re.fullmatch(r"([0-9]+)\.([0-9]+)(?:\.[0-9]+)*", version)
    return None if match is None else (int(match.group(1)), int(match.group(2)))


def version_matches(version):
    """iOS 27.1 and every newer minor version of iOS 27 (27.1.2, 27.2, 27.10) match; 27.0 and iOS 28 do not."""
    key = version_key(version)
    return key is not None and key[0] == RUNTIME_MAJOR and key >= RUNTIME_FLOOR


def build_key(build):
    """Compare build versions by their number and letter groups, so 24B10 sorts above 24B5."""
    return tuple((0, int(part)) if part.isdigit() else (1, part) for part in re.findall(r"\d+|[A-Za-z]+", build))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--name", required=True)
    arguments = parser.parse_args(argv)

    types = [t for t in json.loads(simctl("list", "devicetypes", "-j"))["devicetypes"] if t["name"] == DEVICE_TYPE]
    runtimes = [
        r
        for r in json.loads(simctl("list", "runtimes", "-j"))["runtimes"]
        if r.get("isAvailable")
        and r.get("platform") == "iOS"
        and version_matches(r["version"])
        and any(t["name"] == DEVICE_TYPE for t in r.get("supportedDeviceTypes", []))
    ]
    if not types or not runtimes:
        return 0
    runtime = max(runtimes, key=lambda r: (version_key(r["version"]), build_key(r["buildversion"])))
    sys.stderr.write("runtime " + runtime["identifier"] + " build " + runtime["buildversion"] + "\n")
    print(simctl("create", arguments.name, types[0]["identifier"], runtime["identifier"]).strip())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
