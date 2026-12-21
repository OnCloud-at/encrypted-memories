#!/usr/bin/env python3
"""Read the XcodeGen project: Release settings, embedded app extensions, and the signed bundles."""
import argparse
from functools import cache
from pathlib import Path
import json
import re
import subprocess
import sys

PROFILE_SETTING = re.compile(r'\$\(([A-Z][A-Z0-9_]*)\)')


class ProjectError(ValueError):
    """The project does not declare a supported, unambiguous configuration."""


def load(text):
    # Parse the YAML with Ruby, which every runner and the local toolchain provide, rather than searching text.
    return json.loads(subprocess.check_output([
        'ruby', '-ryaml', '-rjson', '-e',
        'print JSON.generate(YAML.safe_load(STDIN.read, aliases: true))'], input=text, text=True))


def target(project, name):
    try:
        return project['targets'][name]
    except (KeyError, TypeError):
        raise ProjectError(f'project.yml has no target {name}') from None


@cache
def ios_deployment_target():
    from ios_simulator import version_key
    project = load((Path(__file__).resolve().parents[2] / 'project.yml').read_text())
    minimum = version_key(target(project, 'EncryptedMemoriesMobile').get('deploymentTarget'))
    if not minimum:
        raise ProjectError('Invalid iOS deployment target in project.yml')
    return minimum


def release_settings(project, name):
    """Project settings, then target settings; each level applies `base` first and then `Release`.

    The reader does not resolve `configFiles`, setting groups (`groups`/`settingGroups`) or flat settings without
    `base`; project.yml uses none of them for the values that the release reads.
    """
    settings = {}
    for owner in [project, target(project, name)]:
        config = owner.get('settings', {})
        settings.update(config.get('base', {}))
        settings.update(config.get('configs', {}).get('Release', {}))
    return settings


def embedded_extensions(project, host):
    """The app extension targets that the host target embeds, in dependency order."""
    names = []
    for dependency in target(project, host).get('dependencies', []):
        name = dependency.get('target')
        if name is None:
            continue
        kind = str(target(project, name).get('type', ''))
        if kind.startswith('app-extension') and dependency.get('embed', True) is not False:
            names.append(name)
    return names


def bundle_identifier(project, name):
    value = release_settings(project, name).get('PRODUCT_BUNDLE_IDENTIFIER')
    if not isinstance(value, str) or not value or '$(' in value:
        raise ProjectError(f'{name} must set a literal PRODUCT_BUNDLE_IDENTIFIER')
    return value


def signed_bundles(project, host):
    """Each bundle that a distribution build signs with its own profile: the host app, then its extensions.

    Every entry names the build setting that its target reads for PROVISIONING_PROFILE_SPECIFIER, so the
    release can pass one profile per bundle instead of one global profile.
    """
    app = bundle_identifier(project, host)
    bundles = []
    for name in [host] + embedded_extensions(project, host):
        identifier = bundle_identifier(project, name)
        if name != host and not identifier.startswith(app + '.'):
            raise ProjectError(f'{name} bundle identifier {identifier} must start with {app}.')
        specifier = release_settings(project, name).get('PROVISIONING_PROFILE_SPECIFIER')
        match = PROFILE_SETTING.fullmatch(specifier) if isinstance(specifier, str) else None
        if match is None:
            raise ProjectError(f'{name} must read PROVISIONING_PROFILE_SPECIFIER from one build setting')
        bundles.append({'target': name, 'bundle': identifier, 'setting': match.group(1)})
    settings = [bundle['setting'] for bundle in bundles]
    if len(set(settings)) != len(settings):
        raise ProjectError(f'{host} and its extensions must read distinct profile settings: {", ".join(settings)}')
    return bundles


def signing_profiles(project, host, app_bundle, app_profile, extension_profiles):
    """The signed bundles of the host, each with the App Store profile name that the release installs for it."""
    if not isinstance(extension_profiles, dict) or not all(
            isinstance(name, str) and name for name in extension_profiles.values()):
        raise ProjectError('extension profiles must map bundle identifiers to profile names')
    bundles = signed_bundles(project, host)
    if bundles[0]['bundle'] != app_bundle:
        raise ProjectError(f'{host} bundle identifier {bundles[0]["bundle"]} must be {app_bundle}')
    missing = [bundle['bundle'] for bundle in bundles[1:] if bundle['bundle'] not in extension_profiles]
    if missing:
        raise ProjectError('no App Store profile name for ' + ', '.join(missing))
    return [dict(bundle, profile=app_profile if index == 0 else extension_profiles[bundle['bundle']])
            for index, bundle in enumerate(bundles)]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    profiles = commands.add_parser('signing-profiles', help='print the signed bundles with their profile names')
    profiles.add_argument('host')
    profiles.add_argument('--app-bundle', required=True)
    profiles.add_argument('--app-profile', required=True)
    profiles.add_argument('--extension-profiles', required=True, help='a JSON object: bundle identifier to name')
    profiles.add_argument('--project', default='project.yml')
    args = parser.parse_args()
    try:
        with open(args.project, encoding='utf-8') as file:
            project = load(file.read())
        json.dump(signing_profiles(project, args.host, args.app_bundle, args.app_profile,
                                   json.loads(args.extension_profiles)), sys.stdout)
        sys.stdout.write('\n')
    except (ProjectError, OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'project.yml check failed: {error}')
