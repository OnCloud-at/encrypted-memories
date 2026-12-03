#!/usr/bin/env python3
"""Run the distribution check on a built archive and IPA layout with recorded signing tools.

codesign and security are replaced by recorders that report each bundle's fixture; PlistBuddy, plutil, jq and
ditto are the real tools of the macOS runner, so these tests run only on macOS.
"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('validate_apple_distribution.sh')
TEAM = 'TEAM123456'
APP = 'at.oncloud.encryptedmemories'
WIDGET = APP + '.widget'
GROUP = 'group.at.oncloud.encryptedmemories'
APP_PROFILE = 'Encrypted Memories iOS App Store'
WIDGET_PROFILE = 'Encrypted Memories iOS Widget App Store'

CODESIGN = """#!/bin/bash
# codesign --verify ... | --display --verbose=4 <bundle> | --display --entitlements <path> --xml <bundle>
bundle="${@: -1}"
case "$1 $2" in
  "--verify --deep") exit 0 ;;
  "--display --verbose=4") printf 'Authority=Apple Distribution: Test (%s)\\nTeamIdentifier=%s\\n' "$TEAM" "$TEAM" ;;
  "--display --entitlements") cp "$bundle/test-entitlements.plist" "$3" ;;
  *) echo "unexpected codesign $*" >&2; exit 1 ;;
esac
"""
SECURITY = """#!/bin/bash
# security cms -D -i <profile>: the fixture profile is already the decoded plist.
cat "$4"
"""


@unittest.skipUnless(sys.platform == 'darwin', 'The distribution check uses PlistBuddy and ditto of macOS')
class ValidateAppleDistributionTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name, text in [('codesign', CODESIGN), ('security', SECURITY)]:
            (self.bin / name).write_text(text)
            (self.bin / name).chmod(0o755)
        self.app = self.root / 'archive.xcarchive/Products/Applications/EncryptedMemoriesMobile.app'
        self.bundle(self.app, APP, APP_PROFILE, [GROUP], [GROUP])

    def tearDown(self):
        self.directory.cleanup()

    def bundle(self, path, identifier, profile, signed_groups, profile_groups, profile_identifier=None,
               signed_extra=None):
        path.mkdir(parents=True)
        (path / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': identifier, 'CFBundleShortVersionString': '1.2.0', 'CFBundleVersion': '7',
            'ITSAppUsesNonExemptEncryption': False}))
        (path / 'embedded.mobileprovision').write_bytes(plistlib.dumps({
            'Name': profile, 'TeamIdentifier': [TEAM], 'Entitlements': {
                'application-identifier': f'{TEAM}.{profile_identifier or identifier}',
                'com.apple.security.application-groups': profile_groups}}))
        entitlements = {'application-identifier': f'{TEAM}.{profile_identifier or identifier}'}
        if signed_groups:
            entitlements['com.apple.security.application-groups'] = signed_groups
        entitlements.update(signed_extra or {})
        (path / 'test-entitlements.plist').write_bytes(plistlib.dumps(entitlements))

    def widget(self, **overrides):
        arguments = dict(identifier=WIDGET, profile=WIDGET_PROFILE, signed_groups=[GROUP], profile_groups=[GROUP])
        arguments.update(overrides)
        self.bundle(self.app / 'PlugIns/Widget.appex', **arguments)

    def validate(self, profiles=None):
        export = self.root / 'export'
        payload = self.root / 'ipa/Payload'
        payload.mkdir(parents=True)
        shutil.copytree(self.app, payload / self.app.name)
        export.mkdir()
        subprocess.run(['ditto', '-c', '-k', '--keepParent', str(payload), str(export / 'Memories.ipa')], check=True)
        environment = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}', TEAM=TEAM,
                           APPLE_DEVELOPER_TEAM_ID=TEAM, GITHUB_OUTPUT=str(self.root / 'output'),
                           RUNNER_TEMP=str(self.root))
        environment.pop('GITHUB_STEP_SUMMARY', None)
        if profiles is not None:
            environment['SIGNED_PROFILES'] = json.dumps(profiles)
        return subprocess.run(['bash', str(SCRIPT), 'ios', str(self.root / 'archive.xcarchive'), str(export),
                               '1.2.0', '7', APP_PROFILE], env=environment, capture_output=True, text=True)

    def test_an_app_with_its_widget_and_both_profiles_passes(self):
        self.widget()
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Archive {WIDGET}: profile '{WIDGET_PROFILE}', 1 app groups.", result.stdout)
        self.assertIn(f"Exported app {WIDGET}: profile '{WIDGET_PROFILE}', 1 app groups.", result.stdout)

    def test_an_app_without_extensions_passes_without_a_profile_map(self):
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Archive: profile '{APP_PROFILE}', 1 app groups.", result.stdout)

    def test_a_widget_without_an_installed_profile_fails(self):
        self.widget()
        result = self.validate({APP: APP_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Archive profile for {WIDGET}', result.stderr)

    def test_an_installed_widget_profile_without_the_widget_fails(self):
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Archive signed app extensions; actual value was '0'; expected '1'", result.stderr)

    def test_a_widget_with_the_app_profile_fails(self):
        self.widget(profile=APP_PROFILE, profile_identifier=APP)
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"profile name; actual value was '{APP_PROFILE}'; expected '{WIDGET_PROFILE}'", result.stderr)

    def test_a_signed_app_group_that_the_profile_does_not_grant_fails(self):
        self.widget(profile_groups=['group.example.other'])
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"com.apple.security.application-groups entry '{GROUP}'", result.stderr)

    def test_a_widget_outside_the_app_bundle_identifier_fails(self):
        self.widget(identifier='example.widget')
        result = self.validate({APP: APP_PROFILE, 'example.widget': WIDGET_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"expected a prefix of '{APP}.'", result.stderr)

    def test_a_widget_with_a_keychain_group_fails(self):
        # The App Store profile grants TEAM.*, so the profile check alone would accept the app's own group.
        self.widget(signed_extra={'keychain-access-groups': [f'{TEAM}.{APP}']})
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Archive {WIDGET} keychain-access-groups; actual value was present; expected none.',
                      result.stderr)

    def test_a_widget_without_the_app_group_of_the_app_fails(self):
        for groups in [[], ['group.example.other'], [GROUP, 'group.example.other']]:
            with self.subTest(groups=groups):
                shutil.rmtree(self.app / 'PlugIns', ignore_errors=True)
                shutil.rmtree(self.root / 'export', ignore_errors=True)
                shutil.rmtree(self.root / 'ipa', ignore_errors=True)
                self.widget(signed_groups=groups, profile_groups=groups)
                result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Archive {WIDGET} app groups; actual value was '{','.join(sorted(groups))}'; "
                              f"expected '{GROUP}'", result.stderr)

    def test_the_same_app_groups_in_another_order_pass(self):
        other = 'group.at.oncloud.other'
        shutil.rmtree(self.app)
        self.bundle(self.app, APP, APP_PROFILE, [GROUP, other], [GROUP, other])
        self.widget(signed_groups=[other, GROUP], profile_groups=[other, GROUP])
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Archive {WIDGET}: profile '{WIDGET_PROFILE}', 2 app groups.", result.stdout)

    def test_a_bundle_signed_for_debugging_fails(self):
        for target in ['app', 'widget']:
            with self.subTest(target=target):
                for path in [self.app, self.root / 'export', self.root / 'ipa']:
                    shutil.rmtree(path, ignore_errors=True)
                debuggable = {'get-task-allow': True}
                self.bundle(self.app, APP, APP_PROFILE, [GROUP], [GROUP],
                            signed_extra=debuggable if target == 'app' else None)
                self.widget(signed_extra=debuggable if target == 'widget' else None)
                result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
                self.assertNotEqual(result.returncode, 0)
                label = 'Archive' if target == 'app' else f'Archive {WIDGET}'
                self.assertIn(f"Checked {label} get-task-allow; actual value was 'true'", result.stderr)

    def test_a_bundle_with_get_task_allow_false_passes(self):
        shutil.rmtree(self.app)
        self.bundle(self.app, APP, APP_PROFILE, [GROUP], [GROUP], signed_extra={'get-task-allow': False})
        self.widget(signed_extra={'get-task-allow': False})
        result = self.validate({APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_profile_map_that_names_another_app_profile_fails(self):
        result = self.validate({APP: 'Other'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Checked SIGNED_PROFILES', result.stderr)


PKGUTIL = """#!/bin/bash
# pkgutil --check-signature <pkg> | --expand-full <pkg> <destination>: the fixture pkg names the app it holds.
case "$1" in
  --check-signature) echo "Status: signed by a developer certificate issued by Apple for distribution"
    echo "1. 3rd Party Mac Developer Installer: Test ($TEAM)" ;;
  --expand-full) mkdir -p "$3/Payload" && cp -R "$(cat "$2")" "$3/Payload/" ;;
  *) echo "unexpected pkgutil $*" >&2; exit 1 ;;
esac
"""
MAC_APP_PROFILE = 'Encrypted Memories macOS App Store'
MAC_WIDGET_PROFILE = 'Encrypted Memories macOS Widget App Store'


@unittest.skipUnless(sys.platform == 'darwin', 'The distribution check uses PlistBuddy and ditto of macOS')
class ValidateMacDistributionTests(unittest.TestCase):
    """The macOS layout: Contents/, an embedded.provisionprofile and a pkg. Only the app holds keychain groups."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name, text in [('codesign', CODESIGN), ('security', SECURITY), ('pkgutil', PKGUTIL)]:
            (self.bin / name).write_text(text)
            (self.bin / name).chmod(0o755)
        self.app = self.root / 'archive.xcarchive/Products/Applications/Encrypted Memories.app'
        self.bundle(self.app, APP, MAC_APP_PROFILE, signed_extra={'keychain-access-groups': [f'{TEAM}.{APP}']})

    def tearDown(self):
        self.directory.cleanup()

    def bundle(self, path, identifier, profile, signed_extra=None):
        (path / 'Contents').mkdir(parents=True)
        (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': identifier, 'CFBundleShortVersionString': '1.2.0', 'CFBundleVersion': '7',
            'ITSAppUsesNonExemptEncryption': False}))
        (path / 'Contents/embedded.provisionprofile').write_bytes(plistlib.dumps({
            'Name': profile, 'TeamIdentifier': [TEAM], 'Entitlements': {
                'com.apple.application-identifier': f'{TEAM}.{identifier}',
                'com.apple.security.application-groups': [GROUP, f'{TEAM}.*'],
                'keychain-access-groups': [f'{TEAM}.*']}}))
        entitlements = {'com.apple.application-identifier': f'{TEAM}.{identifier}',
                        'com.apple.security.application-groups': [GROUP], 'com.apple.security.app-sandbox': True}
        entitlements.update(signed_extra or {})
        (path / 'test-entitlements.plist').write_bytes(plistlib.dumps(entitlements))

    def widget(self, signed_extra=None):
        self.bundle(self.app / 'Contents/PlugIns/Widget.appex', WIDGET, MAC_WIDGET_PROFILE, signed_extra)

    def validate(self):
        export = self.root / 'export'
        export.mkdir()
        (export / 'Encrypted Memories.pkg').write_text(str(self.app))
        environment = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}', TEAM=TEAM,
                           APPLE_DEVELOPER_TEAM_ID=TEAM, GITHUB_OUTPUT=str(self.root / 'output'),
                           RUNNER_TEMP=str(self.root),
                           SIGNED_PROFILES=json.dumps({APP: MAC_APP_PROFILE, WIDGET: MAC_WIDGET_PROFILE}))
        environment.pop('GITHUB_STEP_SUMMARY', None)
        return subprocess.run(['bash', str(SCRIPT), 'macos', str(self.root / 'archive.xcarchive'), str(export),
                               '1.2.0', '7', MAC_APP_PROFILE], env=environment, capture_output=True, text=True)

    def test_a_mac_app_with_its_widget_passes(self):
        self.widget()
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Archive {WIDGET}: profile '{MAC_WIDGET_PROFILE}', 1 app groups.", result.stdout)
        self.assertIn(f"Exported app {WIDGET}: profile '{MAC_WIDGET_PROFILE}', 1 app groups.", result.stdout)

    def test_a_mac_widget_with_a_keychain_group_fails(self):
        self.widget(signed_extra={'keychain-access-groups': [f'{TEAM}.{APP}']})
        result = self.validate()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Archive {WIDGET} keychain-access-groups; actual value was present; expected none.',
                      result.stderr)

    def test_a_mac_app_without_a_keychain_group_fails(self):
        shutil.rmtree(self.app)
        self.bundle(self.app, APP, MAC_APP_PROFILE)
        self.widget()
        result = self.validate()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Archive keychain access groups; actual count was 0; expected at least 1.', result.stderr)


if __name__ == '__main__':
    unittest.main()
