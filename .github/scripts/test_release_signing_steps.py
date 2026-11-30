#!/usr/bin/env python3
"""Run the signing steps of the Apple release workflow with recorded Apple tools.

fastlane, security and xcrun are replaced by recorders; plutil, PlistBuddy, jq, openssl and ruby are the
real tools of the macOS runner, so these tests run only on macOS.
"""
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

from project_fixture import APP, SHIPPING, WIDGET, with_widget
from xcodegen_project import bundle_identifier, embedded_extensions, load

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = REPO / '.github/workflows/testflight-internal.yml'
TEAM = 'TEAM123456'
APP_PROFILE = 'Encrypted Memories iOS App Store'
WIDGET_PROFILE = 'Encrypted Memories iOS Widget App Store'
# The iOS matrix values of the build job, for the expressions that the tested steps use.
EXPRESSIONS = {
    'matrix.platform': 'iOS', 'matrix.script_platform': 'ios', 'matrix.scheme': 'EncryptedMemoriesMobile',
    'matrix.sdk': 'iphoneos', 'matrix.destination': 'generic/platform=iOS',
    'needs.prepare.outputs.commit_sha': '0' * 40,
    "needs.prepare.outputs.prerelease == 'true' && 'beta' || 'stable'": 'beta',
}

FASTLANE = """#!/bin/bash
set -euo pipefail
if [[ "$1" == "--version" ]]; then echo "fastlane 2.240.0"; exit 0; fi
while (( $# )); do
  case "$1" in
    --app_identifier) bundle="$2"; shift ;;
    --provisioning_name) name="$2"; shift ;;
    --output_path) output="$2"; shift ;;
  esac
  shift
done
echo "$bundle|$name" >> "$RECORD/sigh"
cp "$FIXTURES/$bundle.plist" "$output/profile.mobileprovision"
"""
SECURITY = """#!/bin/bash
# security cms -D -i <profile>: the fixture profile is already the decoded plist.
cat "$4"
"""
XCRUN = """#!/bin/bash
printf '%s\\n' "$@" > "$RECORD/xcrun"
"""


def workflow_steps():
    return {step.get('id'): step for step in load(WORKFLOW.read_text())['jobs']['build']['steps']}


def shipping_project(widget):
    return with_widget() if widget else SHIPPING


@unittest.skipUnless(sys.platform == 'darwin', 'The signing steps use plutil and PlistBuddy of macOS')
class ReleaseSigningStepTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        root = Path(self.directory.name)
        self.source, self.runner, self.bin = root / 'source', root / 'runner', root / 'bin'
        self.record, self.fixtures = root / 'record', root / 'fixtures'
        for path in [self.source / '.github/scripts', self.runner, self.bin, self.record, self.fixtures]:
            path.mkdir(parents=True)
        for name in ['release_failure.sh', 'xcodegen_project.py']:
            shutil.copy2(REPO / '.github/scripts' / name, self.source / '.github/scripts' / name)
        for name, text in [('fastlane', FASTLANE), ('security', SECURITY), ('xcrun', XCRUN)]:
            (self.bin / name).write_text(text)
            (self.bin / name).chmod(0o755)
        key = subprocess.check_output(['openssl', 'ecparam', '-name', 'prime256v1', '-genkey', '-noout'])
        certificate_key = root / 'certificate.key'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                        '-nodes', '-keyout', str(certificate_key), '-subj', '/CN=Release Test', '-days', '2',
                        '-outform', 'DER', '-out', str(root / 'certificate.der')], check=True, capture_output=True)
        self.certificate = (root / 'certificate.der').read_bytes()
        fingerprint = subprocess.check_output(['openssl', 'x509', '-inform', 'DER', '-in', str(root / 'certificate.der'),
                                               '-noout', '-fingerprint', '-sha1'], text=True)
        self.environment = {
            'PATH': f'{self.bin}:{os.environ["PATH"]}', 'HOME': os.environ.get('HOME', str(root)),
            'RUNNER_TEMP': str(self.runner), 'GITHUB_OUTPUT': str(root / 'output'), 'RECORD': str(self.record),
            'FIXTURES': str(self.fixtures), 'APP_STORE_CONNECT_ISSUER_ID': 'issuer', 'APP_STORE_CONNECT_KEY_ID': 'key',
            'APP_STORE_CONNECT_PRIVATE_KEY_BASE64': base64.b64encode(key).decode(),
            'APPLE_DEVELOPER_TEAM_ID': TEAM, 'DISTRIBUTION_SHA1': fingerprint.strip().split('=')[1].replace(':', ''),
            'PROFILE_APP_IDENTIFIER_KEY': 'application-identifier', 'PROFILE_EXPECTED_PLATFORM': 'iOS',
            'PROFILE_NAME': APP_PROFILE, 'PROFILE_PLATFORM': 'ios', 'SIGNED_TARGET': 'EncryptedMemoriesMobile',
            'EXTENSION_PROFILES': json.dumps({WIDGET: WIDGET_PROFILE}),
            'FASTLANE_MIN_VERSION': '2.237.0', 'FASTLANE_MAX_VERSION': '3.0.0',
        }
        self.steps = workflow_steps()

    def tearDown(self):
        self.directory.cleanup()

    def profile_fixture(self, bundle, name, application=None):
        (self.fixtures / f'{bundle}.plist').write_bytes(plistlib.dumps({
            'Name': name, 'TeamIdentifier': [TEAM], 'Platform': ['iOS'], 'IsXcodeManaged': False,
            'ExpirationDate': '2099-01-01T00:00:00Z', 'DeveloperCertificates': [self.certificate],
            'Entitlements': {'application-identifier': application or f'{TEAM}.{bundle}'}}))

    def run_step(self, identifier, **environment):
        script = self.steps[identifier]['run']
        for expression, value in EXPRESSIONS.items():
            script = script.replace('${{ ' + expression + ' }}', value)
        self.assertNotIn('${{', script, 'every expression of the step must be resolved for the test')
        Path(self.environment['GITHUB_OUTPUT']).write_text('')
        return subprocess.run(['bash', '-c', script], cwd=self.source, env=dict(self.environment, **environment),
                              capture_output=True, text=True)

    def outputs(self):
        lines = Path(self.environment['GITHUB_OUTPUT']).read_text().splitlines()
        return dict(line.split('=', 1) for line in lines)

    def install_profiles(self, widget):
        (self.source / 'project.yml').write_text(shipping_project(widget))
        self.profile_fixture(APP, APP_PROFILE)
        self.profile_fixture(WIDGET, WIDGET_PROFILE)
        return self.run_step('profile')

    def test_the_release_matrix_names_a_profile_for_each_embedded_extension_of_each_app(self):
        # The widget of each platform has the same bundle identifier and its own App Store profile.
        project = load((REPO / 'project.yml').read_text())
        expected = {
            'EncryptedMemoriesMobile': {WIDGET: WIDGET_PROFILE},
            'EncryptedMemories': {WIDGET: 'Encrypted Memories macOS Widget App Store'},
        }
        entries = load(WORKFLOW.read_text())['jobs']['build']['strategy']['matrix']['include']
        for entry in entries:
            with self.subTest(platform=entry['platform']):
                profiles = json.loads(entry['extension_profiles'])
                self.assertEqual(profiles, expected[entry['scheme']])
                bundles = [bundle_identifier(project, name) for name in embedded_extensions(project, entry['scheme'])]
                self.assertEqual(sorted(bundles), sorted(profiles))

    def test_an_embedded_widget_gets_its_own_profile_and_build_setting(self):
        result = self.install_profiles(widget=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.record / 'sigh').read_text().splitlines(),
                         [f'{APP}|{APP_PROFILE}', f'{WIDGET}|{WIDGET_PROFILE}'])
        outputs = self.outputs()
        self.assertEqual(outputs['name'], APP_PROFILE)
        self.assertEqual(json.loads(outputs['profiles']), {APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})
        self.assertEqual(json.loads(outputs['settings']), {
            'ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER': APP_PROFILE,
            'ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER': WIDGET_PROFILE})

        options = self.run_step('export-options', SIGNED_PROFILES=outputs['profiles'], INSTALLER_SHA1='')
        self.assertEqual(options.returncode, 0, options.stderr)
        plist = plistlib.loads((self.runner / 'ExportOptions-ios.plist').read_bytes())
        self.assertEqual(plist['provisioningProfiles'], {APP: APP_PROFILE, WIDGET: WIDGET_PROFILE})

        archive = self.run_step('archive', PROFILE_SETTINGS=outputs['settings'], APPLE_RELEASE_VERSION='1.2.0',
                                APPLE_BUILD_NUMBER='7', SOURCE_PACKAGES_PATH='packages', PACKAGE_CACHE_PATH='cache')
        self.assertEqual(archive.returncode, 0, archive.stderr)
        arguments = (self.record / 'xcrun').read_text().splitlines()
        self.assertIn(f'ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER={APP_PROFILE}', arguments)
        self.assertIn(f'ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER={WIDGET_PROFILE}', arguments)
        self.assertFalse([argument for argument in arguments if argument.startswith('PROVISIONING_PROFILE_SPECIFIER')])

    def test_an_app_without_extensions_requests_only_the_app_profile(self):
        result = self.install_profiles(widget=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.record / 'sigh').read_text().splitlines(), [f'{APP}|{APP_PROFILE}'])
        self.assertEqual(json.loads(self.outputs()['profiles']), {APP: APP_PROFILE})

    def test_a_release_source_without_the_project_reader_signs_only_the_app(self):
        (self.source / '.github/scripts/xcodegen_project.py').unlink()
        result = self.install_profiles(widget=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.outputs()['settings']),
                         {'ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER': APP_PROFILE})

    def test_an_extension_without_a_profile_name_stops_before_any_request(self):
        (self.source / 'project.yml').write_text(shipping_project(True))
        result = self.run_step('profile', EXTENSION_PROFILES='{}')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'no App Store profile name for {WIDGET}', result.stderr)
        self.assertFalse((self.record / 'sigh').exists())

    def test_a_widget_profile_for_another_bundle_fails(self):
        (self.source / 'project.yml').write_text(shipping_project(True))
        self.profile_fixture(APP, APP_PROFILE)
        self.profile_fixture(WIDGET, WIDGET_PROFILE, application=f'{TEAM}.{APP}')
        result = self.run_step('profile')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"expected '{TEAM}.{WIDGET}'", result.stderr)

    def test_export_options_refuse_a_profile_map_without_the_app_profile(self):
        for profiles in [{WIDGET: WIDGET_PROFILE}, {APP: 'Other profile', WIDGET: WIDGET_PROFILE}]:
            with self.subTest(profiles=profiles):
                result = self.run_step('export-options', SIGNED_PROFILES=json.dumps(profiles), INSTALLER_SHA1='')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"did not name '{APP_PROFILE}' for {APP}", result.stdout + result.stderr)
                self.assertFalse((self.runner / 'ExportOptions-ios.plist').exists())

    def test_archive_refuses_settings_without_the_app_profile(self):
        result = self.run_step('archive', PROFILE_SETTINGS=json.dumps({'OTHER': 'x'}), APPLE_RELEASE_VERSION='1',
                               APPLE_BUILD_NUMBER='1', SOURCE_PACKAGES_PATH='p', PACKAGE_CACHE_PATH='c')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('did not name the app profile setting', result.stderr)
        self.assertFalse((self.record / 'xcrun').exists())


if __name__ == '__main__':
    unittest.main()
