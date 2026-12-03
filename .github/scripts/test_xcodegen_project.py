#!/usr/bin/env python3
"""Behavior checks for the XcodeGen project reader that the release path shares."""
from pathlib import Path
import subprocess
import sys
import unittest

from xcodegen_project import ProjectError, embedded_extensions, load, release_settings, signed_bundles, signing_profiles

REPO = Path(__file__).resolve().parents[2]
SCRIPT = Path(__file__).with_name('xcodegen_project.py')

WIDGET = """targets:
  App:
    type: application
    dependencies:
      - package: Kit
        product: Core
      - target: Widget
      - target: Helper
        embed: false
      - target: Framework
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: example.photos
      configs:
        Release:
          PROVISIONING_PROFILE_SPECIFIER: $(APP_PROFILE)
  Widget:
    type: app-extension
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: example.photos.widget
      configs:
        Release:
          PROVISIONING_PROFILE_SPECIFIER: $(WIDGET_PROFILE)
  Helper:
    type: app-extension
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: example.photos.helper
  Framework:
    type: framework
"""


class XcodeGenProjectTests(unittest.TestCase):
    def test_release_settings_apply_project_then_target_and_release_over_base(self):
        project = load("""settings:
  base: {A: project, B: project}
  configs:
    Release: {B: project-release}
targets:
  App:
    settings:
      base: {B: target}
      configs:
        Release: {C: target-release}
""")
        self.assertEqual(release_settings(project, 'App'), {'A': 'project', 'B': 'target', 'C': 'target-release'})

    def test_embedded_extensions_skip_packages_frameworks_and_unembedded_targets(self):
        self.assertEqual(embedded_extensions(load(WIDGET), 'App'), ['Widget'])

    def test_signed_bundles_name_each_profile_setting(self):
        self.assertEqual(signed_bundles(load(WIDGET), 'App'), [
            {'target': 'App', 'bundle': 'example.photos', 'setting': 'APP_PROFILE'},
            {'target': 'Widget', 'bundle': 'example.photos.widget', 'setting': 'WIDGET_PROFILE'},
        ])

    def test_the_shipping_project_signs_each_app_with_its_profile_setting(self):
        project = load((REPO / 'project.yml').read_text())
        for host in ['EncryptedMemories', 'EncryptedMemoriesMobile']:
            bundles = signed_bundles(project, host)
            self.assertEqual(bundles[0], {'target': host, 'bundle': 'at.oncloud.encryptedmemories',
                                          'setting': 'ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER'})
            for bundle in bundles[1:]:
                self.assertTrue(bundle['bundle'].startswith('at.oncloud.encryptedmemories.'))

    def test_an_extension_outside_the_app_bundle_identifier_fails(self):
        with self.assertRaisesRegex(ProjectError, 'must start with example.photos.'):
            signed_bundles(load(WIDGET.replace('example.photos.widget', 'example.other')), 'App')

    def test_an_extension_that_shares_the_app_profile_setting_fails(self):
        with self.assertRaisesRegex(ProjectError, 'distinct profile settings'):
            signed_bundles(load(WIDGET.replace('$(WIDGET_PROFILE)', '$(APP_PROFILE)')), 'App')

    def test_a_literal_profile_specifier_fails(self):
        with self.assertRaisesRegex(ProjectError, 'Widget must read PROVISIONING_PROFILE_SPECIFIER'):
            signed_bundles(load(WIDGET.replace('$(WIDGET_PROFILE)', 'Some Profile')), 'App')

    def test_a_derived_bundle_identifier_fails(self):
        with self.assertRaisesRegex(ProjectError, 'literal PRODUCT_BUNDLE_IDENTIFIER'):
            signed_bundles(load(WIDGET.replace('example.photos.widget', '$(PARENT).widget')), 'App')

    def test_an_unknown_target_fails(self):
        with self.assertRaisesRegex(ProjectError, 'no target Missing'):
            signed_bundles(load(WIDGET), 'Missing')

    def test_signing_profiles_name_the_app_and_each_extension_profile(self):
        self.assertEqual(signing_profiles(load(WIDGET), 'App', 'example.photos', 'App Store',
                                          {'example.photos.widget': 'Widget Store'}), [
            {'target': 'App', 'bundle': 'example.photos', 'setting': 'APP_PROFILE', 'profile': 'App Store'},
            {'target': 'Widget', 'bundle': 'example.photos.widget', 'setting': 'WIDGET_PROFILE',
             'profile': 'Widget Store'},
        ])

    def test_an_extension_without_a_profile_name_fails(self):
        with self.assertRaisesRegex(ProjectError, 'no App Store profile name for example.photos.widget'):
            signing_profiles(load(WIDGET), 'App', 'example.photos', 'App Store', {'example.other': 'Other'})

    def test_another_app_bundle_identifier_fails(self):
        with self.assertRaisesRegex(ProjectError, 'must be example.shipping'):
            signing_profiles(load(WIDGET), 'App', 'example.shipping', 'App Store', {})

    def test_an_empty_or_malformed_profile_map_fails(self):
        for profiles in [[], {'example.photos.widget': ''}, {'example.photos.widget': 3}]:
            with self.assertRaisesRegex(ProjectError, 'must map bundle identifiers'):
                signing_profiles(load(WIDGET), 'App', 'example.photos', 'App Store', profiles)

    def test_command_prints_json_and_fails_closed(self):
        # The iOS app embeds its widget, so the real project needs the widget's profile name too.
        widget_profiles = '{"at.oncloud.encryptedmemories.widget": "Encrypted Memories iOS Widget App Store"}'
        result = subprocess.run([sys.executable, str(SCRIPT), 'signing-profiles', 'EncryptedMemoriesMobile',
                                 '--app-bundle', 'at.oncloud.encryptedmemories', '--app-profile', 'App Store',
                                 '--extension-profiles', widget_profiles, '--project', str(REPO / 'project.yml')],
                                capture_output=True, text=True, check=True)
        self.assertIn('"setting": "ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER", "profile": "App Store"',
                      result.stdout)
        self.assertIn('"target": "EncryptedMemoriesMobileWidget", "bundle": "at.oncloud.encryptedmemories.widget", '
                      '"setting": "ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER", '
                      '"profile": "Encrypted Memories iOS Widget App Store"', result.stdout)
        without_widget = subprocess.run([sys.executable, str(SCRIPT), 'signing-profiles', 'EncryptedMemoriesMobile',
                                         '--app-bundle', 'at.oncloud.encryptedmemories', '--app-profile', 'App Store',
                                         '--extension-profiles', '{}', '--project', str(REPO / 'project.yml')],
                                        capture_output=True, text=True)
        self.assertNotEqual(without_widget.returncode, 0)
        self.assertIn('no App Store profile name for at.oncloud.encryptedmemories.widget', without_widget.stderr)
        failed = subprocess.run([sys.executable, str(SCRIPT), 'signing-profiles', 'Missing',
                                 '--app-bundle', 'at.oncloud.encryptedmemories', '--app-profile', 'App Store',
                                 '--extension-profiles', '{}', '--project', str(REPO / 'project.yml')],
                                capture_output=True, text=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn('project.yml check failed: project.yml has no target Missing', failed.stderr)


if __name__ == '__main__':
    unittest.main()
