#!/usr/bin/env python3
"""Behavior checks for the project rewrite of the separately installed upgrade test apps."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts/upgrade-test'))
import build_apps  # noqa: E402
from journey import JourneyError  # noqa: E402
from project_fixture import SHIPPING, WIDGET_TARGET, with_widget  # noqa: E402
from xcodegen_project import embedded_extensions, load, release_settings  # noqa: E402

REPO = Path(__file__).resolve().parents[2]


class WorkingCopyDigestTests(unittest.TestCase):
    def test_a_change_below_every_app_source_root_makes_a_new_build(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            git = lambda *args: subprocess.run(['git', *args], cwd=repo, check=True, capture_output=True)
            git('init', '-q')
            for root in ['App', 'iOSApp', 'iOSWidget']:
                (repo / root).mkdir()
                (repo / root / 'Source.swift').write_text('let value = 1\n')
            git('add', '.')
            git('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-q', '-m', 'base')
            clean = build_apps.working_copy_digest(repo)
            for root in ['App', 'iOSApp', 'iOSWidget']:
                source = repo / root / 'Source.swift'
                source.write_text('let value = 2\n')
                self.assertNotEqual(build_apps.working_copy_digest(repo), clean, root)
                source.write_text('let value = 1\n')
            self.assertEqual(build_apps.working_copy_digest(repo), clean)


    def assert_vendor_file_changes_the_digest(self, files, changed, added=None):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            git = lambda *args: subprocess.run(['git', *args], cwd=repo, check=True, capture_output=True)
            git('init', '-q')
            for relative, text in files.items():
                (repo / relative).parent.mkdir(parents=True, exist_ok=True)
                (repo / relative).write_text(text)
            git('add', '.')
            git('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-q', '-m', 'base')
            clean = build_apps.working_copy_digest(repo)
            original = (repo / changed).read_text()
            (repo / changed).write_text(original + 'changed\n')
            self.assertNotEqual(build_apps.working_copy_digest(repo), clean, changed)
            (repo / changed).write_text(original)
            self.assertEqual(build_apps.working_copy_digest(repo), clean)
            if added:
                (repo / added).write_text('--- a\n+++ b\n')
                self.assertNotEqual(build_apps.working_copy_digest(repo), clean, added)

    def test_a_change_or_a_new_file_of_a_vendored_sdk_patch_makes_a_new_build(self):
        patch_file = 'VendorPatches/sdk-swift/0.0.0/0001-fixture.patch'
        self.assert_vendor_file_changes_the_digest({patch_file: '--- a\n+++ b\n'}, patch_file,
                                                   added='VendorPatches/sdk-swift/0.0.0/0002-new.patch')

    def test_a_change_of_the_pinned_sdk_commit_makes_a_new_build(self):
        pin_file = 'VendorPatches/sdk-swift/0.0.0/UPSTREAM_COMMIT'
        self.assert_vendor_file_changes_the_digest({pin_file: 'a' * 40 + '\n'}, pin_file)


class UpgradeTestProjectTests(unittest.TestCase):
    def rewrite(self, text):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory)
            for relative in ['App/Info.plist', 'iOSApp/Info.plist']:
                (source / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(REPO / relative, source / relative)
            (source / 'project.yml').write_text(text)
            build_apps.test_project(source, REPO, 'iOS')
            return load((source / 'project.yml').read_text())

    def test_the_cached_project_follows_the_current_standalone_runner_files(self):
        project = self.rewrite(SHIPPING)
        runner = project['targets']['UpgradeJourneyUITests']
        self.assertEqual(runner['sources'], [{'path': 'UpgradeUITests', 'type': 'syncedFolder'}])
        self.assertNotIn('dependencies', runner)
        self.assertEqual(runner['deploymentTarget'], project['targets']['EncryptedMemoriesMobile']['deploymentTarget'])

    def test_the_shipping_project_gets_the_test_app_identifier(self):
        project = self.rewrite(SHIPPING)
        for host in build_apps.APP_TARGETS:
            self.assertEqual(release_settings(project, host)['PRODUCT_BUNDLE_IDENTIFIER'], build_apps.TEST_BUNDLE)

    def test_an_embedded_widget_follows_the_test_app_identifier(self):
        project = self.rewrite(with_widget())
        self.assertEqual(embedded_extensions(project, 'EncryptedMemoriesMobile'), [WIDGET_TARGET])
        self.assertEqual(release_settings(project, WIDGET_TARGET)['PRODUCT_BUNDLE_IDENTIFIER'],
                         build_apps.TEST_BUNDLE + '.widget')
        self.assertEqual(release_settings(project, 'EncryptedMemoriesMobile')['PRODUCT_BUNDLE_IDENTIFIER'],
                         build_apps.TEST_BUNDLE)

    def test_an_extension_outside_the_app_identifier_fails(self):
        text = with_widget().replace(
            'PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget', 'PRODUCT_BUNDLE_IDENTIFIER: example.widget')
        with self.assertRaisesRegex(JourneyError, 'must start with at.oncloud.encryptedmemories.'):
            self.rewrite(text)

    def test_an_extension_that_both_apps_embed_is_rewritten_once(self):
        anchor = '    platform: macOS\n'
        text = with_widget()
        self.assertEqual(text.count(anchor), 1)
        text = text.replace(anchor, anchor + '    dependencies:\n      - target: EncryptedMemoriesMobileWidget\n')
        project = self.rewrite(text)
        for host in build_apps.APP_TARGETS:
            self.assertEqual(embedded_extensions(project, host), [WIDGET_TARGET])
        self.assertEqual(release_settings(project, WIDGET_TARGET)['PRODUCT_BUNDLE_IDENTIFIER'],
                         build_apps.TEST_BUNDLE + '.widget')

    def test_a_widget_per_platform_with_one_identifier_follows_each_test_app(self):
        # The widget of each platform shares the bundle identifier; both are rewritten and follow their own app.
        text = with_widget()
        anchor = '    platform: macOS\n'
        self.assertEqual(text.count(anchor), 1)
        text = text.replace(anchor, anchor + '    dependencies:\n      - target: MacWidget\n')
        text = text.replace('schemes:\n', """  MacWidget:
    type: app-extension
    platform: macOS
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget
schemes:
""")
        project = self.rewrite(text)
        self.assertEqual(embedded_extensions(project, 'EncryptedMemories'), ['MacWidget'])
        self.assertEqual(embedded_extensions(project, 'EncryptedMemoriesMobile'), [WIDGET_TARGET])
        for name in ['MacWidget', WIDGET_TARGET]:
            self.assertEqual(release_settings(project, name)['PRODUCT_BUNDLE_IDENTIFIER'],
                             build_apps.TEST_BUNDLE + '.widget', name)

    def test_the_project_of_this_tree_gets_the_test_app_identifiers(self):
        project = self.rewrite((REPO / 'project.yml').read_text())
        for host in build_apps.APP_TARGETS:
            self.assertEqual(release_settings(project, host)['PRODUCT_BUNDLE_IDENTIFIER'], build_apps.TEST_BUNDLE)
            for name in embedded_extensions(project, host):
                self.assertTrue(release_settings(project, name)['PRODUCT_BUNDLE_IDENTIFIER'].startswith(
                    build_apps.TEST_BUNDLE + '.'), name)
        self.assertEqual(embedded_extensions(project, 'EncryptedMemories'), ['EncryptedMemoriesWidget'])
        self.assertEqual(embedded_extensions(project, 'EncryptedMemoriesMobile'), ['EncryptedMemoriesMobileWidget'])

    def test_an_extension_that_does_not_follow_its_app_fails(self):
        # A Release override keeps the iOS app on another identifier, so the rewritten widget is not below it.
        anchor = ('        PRODUCT_NAME: EncryptedMemoriesMobile\n      configs:\n        Release:\n')
        text = with_widget()
        self.assertEqual(text.count(anchor), 1)
        text = text.replace(anchor, anchor + '          PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.mobile\n')
        with self.assertRaisesRegex(JourneyError, f'{WIDGET_TARGET} does not follow the test app bundle identifier'):
            self.rewrite(text)

    def test_an_extension_identifier_on_two_lines_fails(self):
        text = with_widget().replace(
            '        PROVISIONING_PROFILE_SPECIFIER: $(ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER)\n',
            '        PROVISIONING_PROFILE_SPECIFIER: $(ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER)\n'
            '        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget\n')
        with self.assertRaisesRegex(JourneyError, 'exactly one line'):
            self.rewrite(text)


if __name__ == '__main__':
    unittest.main()
