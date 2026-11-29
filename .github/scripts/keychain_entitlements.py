#!/usr/bin/env python3
"""Compare effective Keychain groups with the last supported stable source.

Apple forms an app's Keychain access groups as one ordered list: the `keychain-access-groups`
entries, then the application identifier, then the `com.apple.security.application-groups`
entries. The first entry is the default group of every item that names no group. An app group
can never be the default, because the application identifier always comes before it.
https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps

An update keeps the Keychain contract when the new list starts with the whole previous list and
adds only app groups after it: the default group and every group that holds saved items remain.

An app extension that an app embeds shares Keychain items with the app only through an app group. It never
declares keychain-access-groups, because such an entry could also name the app's own group, which holds the
saved session; it declares no entitlement outside EXTENSION_ENTITLEMENTS of its app's platform either, and a macOS
extension must run in the App Sandbox.
"""
import argparse
from pathlib import Path
import plistlib
import subprocess

from xcodegen_project import ProjectError, embedded_extensions, load, release_settings, target

APP_IDENTIFIER = '$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)'
APP_TARGETS = [('EncryptedMemories', 'macOS'), ('EncryptedMemoriesMobile', 'iOS')]
# The only entitlements that an embedded app extension may declare in its entitlements file, by the platform of its
# app. Code signing adds the application identifier and the team identifier itself. A new entry, such as network
# access, is a deliberate change of this list.
EXTENSION_ENTITLEMENTS = {
    'iOS': {'com.apple.security.application-groups'},
    'macOS': {'com.apple.security.application-groups', 'com.apple.security.app-sandbox'},
}
# The entitlements that an embedded app extension must declare with exactly this value: a macOS app extension runs
# only in the App Sandbox.
REQUIRED_EXTENSION_ENTITLEMENTS = {'iOS': {}, 'macOS': {'com.apple.security.app-sandbox': True}}


class EntitlementError(ValueError):
    """The update changes the Keychain access contract."""


def compare_groups(previous, current):
    changed = []
    for name in sorted(previous.keys() | current.keys()):
        before, after = previous.get(name), current.get(name)
        if before is None or after is None:
            changed.append(name)
            continue
        kept = after['groups'][:len(before['groups'])] == before['groups']
        added = after['groups'][len(before['groups']):]
        if not kept or any(group not in after['app_groups'] for group in added):
            changed.append(f"{name} ({after['source']})")
    if changed:
        raise EntitlementError('Keychain access groups changed: ' + ', '.join(changed))


def string_list(entitlements, key, path):
    values = entitlements.get(key, [])
    if not isinstance(values, list) or not all(isinstance(value, str) for value in values):
        raise EntitlementError(f'Invalid {key}: {path}')
    return values


def committed_entitlements(project, name, read):
    """The entitlements file of a target and its path, or an empty dictionary without a file."""
    if 'entitlements' in target(project, name):
        # XcodeGen would write this file itself; the check reads only a committed entitlements file.
        raise EntitlementError(f'{name}: declare CODE_SIGN_ENTITLEMENTS instead of an XcodeGen entitlements key')
    path = release_settings(project, name).get('CODE_SIGN_ENTITLEMENTS')
    entitlements = plistlib.loads(read(path)) if path else {}
    if not isinstance(entitlements, dict):
        raise EntitlementError(f'{name}: the entitlements file is not a dictionary: {path}')
    return entitlements, path


def check_extension(project, name, platform, read):
    entitlements, path = committed_entitlements(project, name, read)
    if 'keychain-access-groups' in entitlements:
        raise EntitlementError(
            f'{name}: an app extension must not declare keychain-access-groups; it shares Keychain items only '
            f'through its app group ({path})')
    allowed = EXTENSION_ENTITLEMENTS[platform]
    unexpected = sorted(set(entitlements) - allowed)
    if unexpected:
        raise EntitlementError(f'{name}: {platform} app extension entitlements outside {sorted(allowed)}: '
                               f'{", ".join(unexpected)} ({path})')
    for key, value in REQUIRED_EXTENSION_ENTITLEMENTS[platform].items():
        # `is` keeps a plist integer 1 from passing for the boolean true.
        if entitlements.get(key) is not value:
            raise EntitlementError(f'{name}: a {platform} app extension must set {key} to {value} ({path})')
    string_list(entitlements, 'com.apple.security.application-groups', path)


def snapshot(root, revision=None):
    def read(path):
        if revision:
            return subprocess.check_output(['git', 'show', revision + ':' + path], cwd=root)
        return (root / path).read_bytes()
    project = load(read('project.yml').decode())
    result = {}
    for target_name, platform in APP_TARGETS:
        for extension in embedded_extensions(project, target_name):
            check_extension(project, extension, platform, read)
        entitlements, path = committed_entitlements(project, target_name, read)
        bundle = release_settings(project, target_name)['PRODUCT_BUNDLE_IDENTIFIER']
        def resolve(key):
            return [group.replace('$(PRODUCT_BUNDLE_IDENTIFIER)', bundle) for group in string_list(entitlements, key, path)]
        keychain = resolve('keychain-access-groups')
        app_groups = resolve('com.apple.security.application-groups')
        groups = []
        for group in keychain + [APP_IDENTIFIER.replace('$(PRODUCT_BUNDLE_IDENTIFIER)', bundle)] + app_groups:
            if group not in groups:
                groups.append(group)
        result[platform] = {'source': path or 'project.yml (no entitlements file)', 'groups': groups,
                            'app_groups': sorted(set(app_groups))}
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('previous', type=Path)
    parser.add_argument('current', type=Path)
    args = parser.parse_args()
    try:
        compare_groups(snapshot(args.previous), snapshot(args.current))
    except (EntitlementError, ProjectError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'Release Keychain check failed: {error}')
