#!/usr/bin/env python3
"""Behavior checks for the release entitlement comparison."""
import plistlib
from pathlib import Path
import subprocess
import tempfile
import unittest

from keychain_entitlements import compare_groups, snapshot, EntitlementError
from project_fixture import SHIPPING, WIDGET, with_widget

APP_GROUP = 'group.at.oncloud.encryptedmemories'
IOS_ENTITLEMENTS = 'iOSApp/EncryptedMemoriesMobile.entitlements'
IOS_ANCHOR = '        PRODUCT_NAME: EncryptedMemoriesMobile\n'
WIDGET_ENTITLEMENTS = 'iOSWidget/EncryptedMemoriesMobileWidget.entitlements'
WIDGET_ANCHOR = f'        PRODUCT_BUNDLE_IDENTIFIER: {WIDGET}\n'
MAC_WIDGET_TARGET = 'EncryptedMemoriesMacWidget'
MAC_WIDGET_ENTITLEMENTS = 'MacWidget/EncryptedMemoriesMacWidget.entitlements'
SANDBOX = 'com.apple.security.app-sandbox'


def entry(groups, app_groups=(), source='file'):
    return {'source': source, 'groups': list(groups), 'app_groups': sorted(app_groups)}


class ReleaseProject:
    """A Git copy of the release configuration of both apps, tagged as the last stable release.

    Like v1.1.0, the iOS app has no entitlements file and the macOS app names its own Keychain group.
    """

    def __init__(self, directory):
        self.root = Path(directory)
        (self.root / 'App').mkdir()
        (self.root / 'iOSApp').mkdir()
        (self.root / 'project.yml').write_text(SHIPPING)
        # The macOS entitlements of v1.1.0: the app's own Keychain group, no App Group.
        (self.root / 'App/EncryptedMemories.entitlements').write_bytes(plistlib.dumps({
            'com.apple.security.app-sandbox': True,
            'keychain-access-groups': ['$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)']}))
        for arguments in [['init', '-q'], ['add', '.'],
                          ['-c', 'user.name=test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'release'],
                          ['tag', 'v1.1.0']]:
            subprocess.run(['git', *arguments], cwd=self.root, check=True)

    def give_ios_entitlements(self, value):
        text = (self.root / 'project.yml').read_text()
        self_check = text.count(IOS_ANCHOR)
        if self_check != 1:
            raise AssertionError(f'expected one iOS anchor, found {self_check}')
        (self.root / 'project.yml').write_text(text.replace(
            IOS_ANCHOR, IOS_ANCHOR + f'        CODE_SIGN_ENTITLEMENTS: {IOS_ENTITLEMENTS}\n'))
        (self.root / IOS_ENTITLEMENTS).write_bytes(plistlib.dumps(value))

    def embed_widget(self, value):
        """The iOS app embeds the widget extension, signed with an entitlements file that holds `value`."""
        text = with_widget((self.root / 'project.yml').read_text())
        if text.count(WIDGET_ANCHOR) != 1:
            raise AssertionError('expected one widget anchor')
        (self.root / 'project.yml').write_text(text.replace(
            WIDGET_ANCHOR, WIDGET_ANCHOR + f'        CODE_SIGN_ENTITLEMENTS: {WIDGET_ENTITLEMENTS}\n'))
        (self.root / 'iOSWidget').mkdir(exist_ok=True)
        (self.root / WIDGET_ENTITLEMENTS).write_bytes(plistlib.dumps(value))

    def embed_mac_widget(self, value):
        """The macOS app embeds a widget extension, signed with an entitlements file that holds `value`."""
        text = (self.root / 'project.yml').read_text()
        anchor = '    platform: macOS\n'
        if text.count(anchor) != 1 or text.count('schemes:\n') != 1:
            raise AssertionError('expected one macOS anchor and one schemes key')
        text = text.replace(anchor, anchor + f'    dependencies:\n      - target: {MAC_WIDGET_TARGET}\n')
        text = text.replace('schemes:\n', f"""  {MAC_WIDGET_TARGET}:
    type: app-extension
    platform: macOS
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget
        CODE_SIGN_ENTITLEMENTS: {MAC_WIDGET_ENTITLEMENTS}
schemes:
""")
        (self.root / 'project.yml').write_text(text)
        (self.root / 'MacWidget').mkdir(exist_ok=True)
        (self.root / MAC_WIDGET_ENTITLEMENTS).write_bytes(plistlib.dumps(value))


class KeychainEntitlementTests(unittest.TestCase):
    def test_configuration_resolves_explicit_and_implicit_groups(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'App').mkdir()
            (root / 'App/EncryptedMemories.entitlements').write_bytes(plistlib.dumps({
                'keychain-access-groups': ['$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)']}))
            (root / 'project.yml').write_text("""targets:
  EncryptedMemories:
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: example.photos
        CODE_SIGN_ENTITLEMENTS: App/EncryptedMemories.entitlements
  EncryptedMemoriesMobile:
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: example.photos
""")
            original = snapshot(root)
            self.assertEqual([value['groups'] for value in original.values()],
                             [['$(AppIdentifierPrefix)example.photos']] * 2)
            (root / 'project.yml').write_text((root / 'project.yml').read_text().replace(
                'example.photos', 'example.changed'))
            with self.assertRaisesRegex(EntitlementError, 'App/EncryptedMemories.entitlements'):
                compare_groups(original, snapshot(root))

    def test_an_app_group_entitlements_file_on_the_ios_app_keeps_the_release_contract(self):
        # The widget gives the iOS app its first entitlements file. The earlier check keyed the
        # groups by file path and failed with "iOS: <file>, iOS: project.yml (implicit group)".
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            previous = snapshot(project.root, 'v1.1.0')
            project.give_ios_entitlements({'com.apple.security.application-groups': [APP_GROUP]})
            current = snapshot(project.root)
            compare_groups(previous, current)
            self.assertEqual(current['iOS']['groups'],
                             ['$(AppIdentifierPrefix)at.oncloud.encryptedmemories', APP_GROUP])
            self.assertEqual(current['iOS']['source'], IOS_ENTITLEMENTS)
            self.assertEqual(current['macOS'], previous['macOS'])

    def test_a_keychain_group_in_the_new_ios_entitlements_file_still_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            previous = snapshot(project.root, 'v1.1.0')
            project.give_ios_entitlements({'keychain-access-groups': ['$(AppIdentifierPrefix)shared'],
                                           'com.apple.security.application-groups': [APP_GROUP]})
            current = snapshot(project.root)
            # Apple's order: keychain groups, then the application identifier, then app groups.
            self.assertEqual(current['iOS']['groups'], ['$(AppIdentifierPrefix)shared',
                                                        '$(AppIdentifierPrefix)at.oncloud.encryptedmemories', APP_GROUP])
            with self.assertRaisesRegex(EntitlementError, f'iOS \\({IOS_ENTITLEMENTS}\\)'):
                compare_groups(previous, current)

    def test_an_xcodegen_entitlements_key_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            text = (project.root / 'project.yml').read_text()
            self.assertEqual(text.count('  EncryptedMemoriesMobile:\n    type: application\n'), 1)
            (project.root / 'project.yml').write_text(text.replace(
                '  EncryptedMemoriesMobile:\n    type: application\n',
                '  EncryptedMemoriesMobile:\n    type: application\n    entitlements:\n'
                f'      path: {IOS_ENTITLEMENTS}\n'))
            with self.assertRaisesRegex(EntitlementError, 'CODE_SIGN_ENTITLEMENTS'):
                snapshot(project.root)

    def test_a_widget_that_holds_only_the_app_group_keeps_the_release_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            previous = snapshot(project.root, 'v1.1.0')
            project.give_ios_entitlements({'com.apple.security.application-groups': [APP_GROUP]})
            project.embed_widget({'com.apple.security.application-groups': [APP_GROUP]})
            compare_groups(previous, snapshot(project.root))

    def test_a_widget_with_a_keychain_group_fails_even_when_the_app_keeps_its_groups(self):
        # The profile grants TEAM.*, so a widget entry naming the app's own group would let the widget read the
        # saved session, and the app's list alone would still pass the comparison.
        for groups in [['$(AppIdentifierPrefix)at.oncloud.encryptedmemories'], []]:
            with self.subTest(groups=groups), tempfile.TemporaryDirectory() as directory:
                project = ReleaseProject(directory)
                project.give_ios_entitlements({'com.apple.security.application-groups': [APP_GROUP]})
                project.embed_widget({'keychain-access-groups': groups,
                                      'com.apple.security.application-groups': [APP_GROUP]})
                with self.assertRaisesRegex(
                        EntitlementError,
                        f'EncryptedMemoriesMobileWidget: an app extension must not declare keychain-access-groups.*'
                        f'{WIDGET_ENTITLEMENTS}'):
                    snapshot(project.root)

    def test_a_widget_entitlement_outside_the_allow_list_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            project.embed_widget({'com.apple.security.application-groups': [APP_GROUP],
                                  'com.apple.developer.icloud-services': ['CloudKit']})
            with self.assertRaisesRegex(EntitlementError, 'outside .*com.apple.developer.icloud-services'):
                snapshot(project.root)

    def test_a_sandboxed_macos_widget_with_the_app_group_keeps_the_release_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            previous = snapshot(project.root, 'v1.1.0')
            project.embed_mac_widget({SANDBOX: True, 'com.apple.security.application-groups': [APP_GROUP]})
            compare_groups(previous, snapshot(project.root))

    def test_the_macos_app_that_gains_the_app_group_of_its_widget_keeps_the_release_contract(self):
        # The macOS widget gives the macOS app the App Group: it follows the app's own Keychain group and its
        # application identifier, so the default group and the group of the saved session stay first.
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            previous = snapshot(project.root, 'v1.1.0')
            app_entitlements = project.root / 'App/EncryptedMemories.entitlements'
            value = plistlib.loads(app_entitlements.read_bytes())
            value['com.apple.security.application-groups'] = [APP_GROUP]
            app_entitlements.write_bytes(plistlib.dumps(value))
            project.embed_mac_widget({SANDBOX: True, 'com.apple.security.application-groups': [APP_GROUP]})
            current = snapshot(project.root)
            compare_groups(previous, current)
            self.assertEqual(current['macOS']['groups'], previous['macOS']['groups'] + [APP_GROUP])
            self.assertEqual(previous['macOS']['groups'], ['$(AppIdentifierPrefix)at.oncloud.encryptedmemories'])

    def test_a_macos_widget_outside_the_app_sandbox_fails(self):
        for value in [{}, {SANDBOX: False}, {SANDBOX: 1}]:
            with self.subTest(value=value), tempfile.TemporaryDirectory() as directory:
                project = ReleaseProject(directory)
                project.embed_mac_widget(dict(value, **{'com.apple.security.application-groups': [APP_GROUP]}))
                with self.assertRaisesRegex(
                        EntitlementError, f'{MAC_WIDGET_TARGET}: a macOS app extension must set {SANDBOX} to True'):
                    snapshot(project.root)

    def test_a_macos_widget_with_network_access_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            project.embed_mac_widget({SANDBOX: True, 'com.apple.security.network.client': True,
                                      'com.apple.security.application-groups': [APP_GROUP]})
            with self.assertRaisesRegex(EntitlementError, 'macOS app extension entitlements outside .*network.client'):
                snapshot(project.root)

    def test_an_ios_widget_with_the_macos_sandbox_key_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            project.embed_widget({SANDBOX: True, 'com.apple.security.application-groups': [APP_GROUP]})
            with self.assertRaisesRegex(EntitlementError, f'iOS app extension entitlements outside .*{SANDBOX}'):
                snapshot(project.root)

    def test_an_entitlements_file_that_is_not_a_dictionary_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            project.embed_widget([APP_GROUP])
            with self.assertRaisesRegex(EntitlementError, 'the entitlements file is not a dictionary'):
                snapshot(project.root)

    def test_a_widget_with_an_xcodegen_entitlements_key_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            project = ReleaseProject(directory)
            project.embed_widget({'com.apple.security.application-groups': [APP_GROUP]})
            text = (project.root / 'project.yml').read_text()
            anchor = '  EncryptedMemoriesMobileWidget:\n    type: app-extension\n'
            self.assertEqual(text.count(anchor), 1)
            (project.root / 'project.yml').write_text(text.replace(
                anchor, anchor + f'    entitlements:\n      path: {WIDGET_ENTITLEMENTS}\n'))
            with self.assertRaisesRegex(EntitlementError, 'EncryptedMemoriesMobileWidget: declare CODE_SIGN_ENTITLEMENTS'):
                snapshot(project.root)

    def test_same_groups_preserve_the_release_contract(self):
        groups = ['TEAM.example.photos']
        compare_groups({'macOS': entry(groups), 'iOS': entry(groups)},
                       {'macOS': entry(groups), 'iOS': entry(groups, source='other file')})

    def test_an_added_app_group_after_the_previous_groups_is_accepted(self):
        compare_groups({'iOS': entry(['TEAM.app'])}, {'iOS': entry(['TEAM.app', 'group.app'], ['group.app'])})

    def test_changed_group_fails_and_names_the_file(self):
        with self.assertRaisesRegex(EntitlementError, 'App/EncryptedMemories.entitlements'):
            compare_groups({'macOS': entry(['shared-group'])},
                           {'macOS': entry(['different-group'], source='App/EncryptedMemories.entitlements')})

    def test_new_keychain_group_fails_even_after_the_previous_groups(self):
        with self.assertRaisesRegex(EntitlementError, 'iOS'):
            compare_groups({'iOS': entry(['TEAM.app'])}, {'iOS': entry(['TEAM.app', 'TEAM.shared'])})

    def test_new_default_group_fails(self):
        with self.assertRaisesRegex(EntitlementError, 'iOS'):
            compare_groups({'iOS': entry(['TEAM.app'])}, {'iOS': entry(['TEAM.shared', 'TEAM.app'])})

    def test_removing_a_group_fails(self):
        with self.assertRaises(EntitlementError):
            compare_groups({'macOS': entry(['TEAM.app', 'group.app'], ['group.app'])}, {'macOS': entry(['TEAM.app'])})

    def test_a_missing_platform_fails(self):
        with self.assertRaisesRegex(EntitlementError, 'iOS'):
            compare_groups({'iOS': entry(['TEAM.app'])}, {})


if __name__ == '__main__':
    unittest.main()
