#!/usr/bin/env python3
"""The Simulator runtime pin of the upgrade journey: an iOS version, never a build.

xcodebuild -downloadPlatform selects an iOS version, never a build. Apple can serve more than one build for the
same version, even within one release run (hosted run 45890080546 received 23F73 and 23F77 for iOS 26.5), and it
replaces a build under a version at any time. A pin by build fails a release for a reason that is no defect. The pin
therefore names the version (`runtime_version` of release_upgrade_config.json), every build of that version is
accepted, and the build that a run actually uses goes into its evidence and its job summary.
"""
import argparse
import os
from pathlib import Path
import plistlib
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / ".github/scripts"))
from release_upgrade import PINS  # noqa: E402

VERSION = re.compile(r'[0-9]+\.[0-9]+')


def version_key(version):
    """(major, minor) of an iOS version such as 27.2 or 27.2.1; None when the text is no version."""
    match = re.fullmatch(r'([0-9]+)\.([0-9]+)(?:\.[0-9]+)*', str(version))
    return None if match is None else (int(match.group(1)), int(match.group(2)))


def requested_runtime(environ=None):
    """The pinned iOS version, from the environment or, without one, from the newest_runtime configuration.

    The result names the version and its major version. A supplied version must be a major.minor version."""
    environ = os.environ if environ is None else environ
    supplied = environ.get('UPGRADE_RUNTIME_VERSION')
    if supplied is None:
        supplied = next(pin['runtime_version'] for key, pin in PINS.items() if key[0] == 'iOS' and pin.get('newest_runtime'))
    elif not VERSION.fullmatch(supplied):
        raise ValueError('The Simulator runtime version must be a major.minor version such as 27.2')
    return {'version': supplied, 'major': supplied.split('.')[0]}


def select_image(root, expected):
    """Return (runtime image, build) of the single exported runtime of the pinned version.

    Only the version must match: the export is the iOS version that xcodebuild was asked for, and every build of it is
    accepted. A runtime of another version is a real defect."""
    root = Path(root)
    bundles = list(root.glob('*.exportedBundle'))
    if len(bundles) != 1:
        raise ValueError('Expected exactly one exported Simulator runtime bundle')
    with (bundles[0] / 'ExportedMetadata.plist').open('rb') as stream:
        metadata = plistlib.load(stream)['MobileAssetProperties']
    if metadata.get('SimulatorVersion') != expected['version']:
        raise ValueError(f"Exported Simulator runtime {metadata.get('SimulatorVersion')} "
                         f"({metadata.get('Build')}) is not the pinned version {expected['version']}")
    images = list((bundles[0] / 'Restore').glob('*.dmg'))
    if len(images) != 1:
        raise ValueError('Expected exactly one Simulator runtime image')
    return images[0], str(metadata.get('Build'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('export_root', help='Directory that xcodebuild -downloadPlatform exported to')
    arguments = parser.parse_args()
    try:
        expected = requested_runtime()
        image, build = select_image(arguments.export_root, expected)
    except ValueError as error:
        sys.exit(str(error))
    message = f"Exported iOS Simulator runtime {expected['version']}, build {build}"
    print(message, file=sys.stderr)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as summary:
            summary.write(message + '\n\n')
    print(image)


if __name__ == '__main__':
    main()
