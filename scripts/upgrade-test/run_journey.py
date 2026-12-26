#!/usr/bin/env python3
"""Run install-over UI journeys on an owned simulator or the macOS runner."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import sys
import threading
import uuid
import time

from build_apps import build_app, clean_environment, command, output, release_metadata, verify_bundle_metadata
from journey import JourneyError, SetupError, run_cases
from server import FixtureServer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / ".github/scripts"))
from ios_simulator import IOS_RUNTIME_PREFIX, build_key, iphone_rank, version_key
from run_with_timeout_retry import end_group
from xcodegen_project import ios_deployment_target
sys.path.insert(0, str(Path(__file__).resolve().parent))
from runtime_pin import requested_runtime

BUNDLE = 'at.oncloud.encryptedmemories.upgrade-test'
POINTS = ['backup.claimed', 'backup.remoteReceipt', 'backup.localRecord',
          'model.partial', 'model.installRecord', 'model.promoted',
          'index.beforeCommit', 'index.afterCommit', 'index.embed',
          'thumbnail.beforeLoad', 'thumbnail.stored', 'thumbnail.afterLoad']
LIMITATION = ('macOS-Keychain-Persistenz über das Update wird nicht im Prüfbau geprüft; '
              'abgedeckt durch iOS-Simulator und Entitlement-Vergleich.')
CONSENT_LIMITATION = 'The backup journey requires consent already saved on disk.'

# xcodebuild needs its own time to start the UI runner before XCTest starts a test case. On the loaded hosted
# runner this startup took 160 s, nearly the whole former preparation budget, and the UI test never ran. The
# preparation budget therefore starts with the first test case, the app's own arrival at its checkpoint, or the end
# of the UI run, whichever comes first; the verification budget starts with the first test case or the end of the
# run. A runner that never starts a test case still fails after UI_STARTUP_SECONDS.
UI_TEST_STARTED = re.compile(r"^Test Case '[^']+' started\.$", re.M)
UI_STARTUP_SECONDS = 600
PREPARATION_SECONDS = 180
VERIFICATION_SECONDS = 240
AX_FAILURES = {
    'XCTDaemonErrorDomain Code=18': 'Timed out waiting for AX loaded notification',
    'com.apple.dt.XCTest.XCTFuture Code=1000': 'Timed out while loading Accessibility.',
}


class UnconfirmedResult(JourneyError):
    kind = 'journey result unconfirmed'


class RetryExhausted(SetupError):
    kind = 'retry exhausted'


class StartupFailure(SetupError):
    """The simulator or XCTest failed before a test could run."""

    def __init__(self, message, *, startup_log=None):
        super().__init__(message)
        self.startup_log = startup_log


class CaseRetry:
    def __init__(self, label):
        self.label = label
        self.used = False

    def consume(self, reason):
        message = str(reason) if str(reason).startswith(self.label) else f'{self.label}: {reason}'
        if self.used:
            raise RetryExhausted(message)
        self.used = True
        summary(f'Infrastructure: {message}. Retrying once.')


METADATA_SCOPE = ('The gate requires installed CFBundleShortVersionString and CFBundleVersion to equal '
                  'the published release data string-for-string before every old and new probe starts. '
                  'External authentication-header acceptance remains unverified.')


class NoCompatibleRuntime(SetupError):
    """The runtime inventory succeeded, but no available release fits this configuration."""


def describe_runtime(runtime):
    return (f"{runtime.get('identifier')} ({runtime.get('version')}, build {runtime.get('buildversion')}, "
            f"{'available' if runtime.get('isAvailable') else 'unavailable'})")


def standard_iphone(name):
    return name.startswith('iPhone ') and not name.startswith('iPhone Duo')


def select_ios_runtime(runtimes, expected=None, device='iPhone'):
    """Keep each major separate. Select the newest compatible release, then its newest build.

    The canonical identifier excludes device-specific variants such as iOS-27-2-iPhone19-4. The
    bundle and the booted device must still match the selected build, even with sibling builds.
    """
    installed = [r for r in runtimes if str(r.get('identifier', '')).startswith(IOS_RUNTIME_PREFIX)]
    listing = ', '.join(describe_runtime(r) for r in installed) or 'no iOS runtime'
    releases = [r for r in installed if r.get('identifier') == IOS_RUNTIME_PREFIX + str(r.get('version')).replace('.', '-')
                and r.get('platform', 'iOS') == 'iOS' and not r.get('isInternal')]
    minimum = ios_deployment_target()
    releases = [r for r in releases if (version_key(r.get('version')) or ()) >= minimum and
                ('supportedDeviceTypes' not in r or any(standard_iphone(t.get('name', '')) for t in r['supportedDeviceTypes']))]
    if expected is None:
        newest = max((version_key(r['version']) for r in releases if r.get('isAvailable') is True), default=None)
        if not newest:
            raise NoCompatibleRuntime(f'No compatible iOS Simulator runtime is installed: {listing}')
        expected = {'version': f'{newest[0]}.0'}
    wanted = version_key(expected['version'])
    same_major = [r for r in releases if (version_key(r.get('version')) or (None,))[0] == wanted[0]]
    if not same_major:
        raise NoCompatibleRuntime(f"No iOS {wanted[0]} Simulator runtime is installed: expected {expected['version']} "
                                  f"or newer, installed {listing}")
    usable = [r for r in same_major if version_key(r['version']) >= wanted]
    if not usable:
        raise NoCompatibleRuntime(f"No iOS Simulator runtime of {expected['version']} or newer in iOS {wanted[0]} "
                                  f"is installed: installed {listing}")
    available = [r for r in usable if r.get('isAvailable') is True]
    if not available:
        raise NoCompatibleRuntime(f"The iOS Simulator runtime {expected['version']} or newer is installed but unavailable: "
                                  + ', '.join(describe_runtime(r) for r in usable))
    return max(available, key=lambda r: (version_key(r['version']), build_key(str(r.get('buildversion', '')))))


def bundle_build(bundle_path):
    """Return the build that a Simulator runtime bundle states about itself.

    Every runtime bundle writes its build into SystemVersion.plist under its RuntimeRoot;
    two installed builds of one iOS version share the identifier but never this content.
    """
    plist = (Path(bundle_path) / 'Contents/Resources/RuntimeRoot/System/Library/CoreServices/'
             'SystemVersion.plist')
    with plist.open('rb') as stream:
        return plistlib.load(stream)['ProductBuildVersion']


def verify_selected_runtime(runtime):
    """Stop before any device exists when the bundle on disk contradicts the registry entry that was selected.

    simctl create receives the selected entry's bundle path, so the device uses that bundle's runtime. The bundle states
    its own build, and that build must equal the build of the selected entry: a registered entry whose bundle states
    another build proves the registry wrong, and a registered entry without a readable bundle cannot prove which build
    a device would run. No build list takes part: every build of the pinned version is accepted.
    """
    bundle = runtime.get('bundlePath')
    stated = None
    if bundle:
        try:
            stated = bundle_build(bundle)
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise SetupError('The selected iOS Simulator runtime ' + str(runtime.get('identifier'))
                               + ' has an unreadable bundle ' + str(bundle) + ': ' + str(error)) from error
    if stated is None:
        raise SetupError('The selected iOS Simulator runtime ' + str(runtime.get('identifier'))
                           + ' does not report a bundle path')
    if stated != runtime.get('buildversion'):
        raise SetupError('The selected iOS Simulator runtime bundle ' + bundle + ' states build ' + stated
                           + ', but the registry lists build ' + str(runtime.get('buildversion')) + ' for '
                           + str(runtime.get('identifier')))


def verify_booted_runtime(simulator, runtime):
    """The booted device must run the selected runtime: the build and the version it reports must equal the selected ones.

    `simctl getenv` reads the runtime variables of the booted device. A device that boots a sibling build of the same
    version fails here, whichever builds are installed."""
    reported = {}
    for name in ('SIMULATOR_RUNTIME_BUILD_VERSION', 'SIMULATOR_RUNTIME_VERSION'):
        try:
            reported[name] = output(['xcrun', 'simctl', 'getenv', simulator, name]).strip()
        except (subprocess.CalledProcessError, OSError) as error:
            raise SetupError(f'The runtime of the booted Simulator {simulator} cannot be read ({name}): {error}') from error
    if (reported['SIMULATOR_RUNTIME_BUILD_VERSION'] != runtime.get('buildversion')
            or reported['SIMULATOR_RUNTIME_VERSION'] != runtime.get('version')):
        raise SetupError(
            f"The Simulator {simulator} booted iOS {reported['SIMULATOR_RUNTIME_VERSION']} build "
            f"{reported['SIMULATOR_RUNTIME_BUILD_VERSION']}, not the selected iOS {runtime.get('version')} build "
            f"{runtime.get('buildversion')}")


def requested_ios_runtime():
    try:
        expected = requested_runtime()
    except ValueError as error:
        raise SetupError(str(error)) from error
    device = os.environ.get('UPGRADE_DEVICE', 'iPhone')
    if device != 'iPhone':
        raise SetupError('Unknown upgrade Simulator device: ' + device)
    major = os.environ.get('UPGRADE_OS')
    if expected and major and major != expected['major']:
        raise SetupError('The Simulator runtime does not match the requested OS')
    if not expected and major:
        expected = {'version': major + '.0'}
    return expected, device


def installed_ios_runtime(expected, device):
    runtimes = json.loads(output(['xcrun', 'simctl', 'list', 'runtimes', '--json']))['runtimes']
    runtime = select_ios_runtime(runtimes, expected, device)
    verify_selected_runtime(runtime)
    return runtime


def summary(message):
    print(message, flush=True)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as report:
            report.write(message + '\n\n')


def read_backup_consent(preferences):
    try:
        values = plistlib.loads(preferences.read_bytes())
    except FileNotFoundError:
        return None
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise JourneyError('Unreadable backup preferences in the owned app container') from error
    if not isinstance(values, dict):
        raise JourneyError('Unreadable backup preferences: expected a preference dictionary')
    return values.get('photoBackup.enabled.v1')


def wait_saved_backup_consent(preferences, deadline):
    # The selected task stays held. This wait uses the remainder of its preparation budget.
    while True:
        if read_backup_consent(preferences) is True:
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise JourneyError('The old app has no saved backup consent: photoBackup.enabled.v1 must be true')
        time.sleep(min(0.2, remaining))


def verify_saved_backup_consent(preferences, before):
    after = read_backup_consent(preferences)
    if before is not True or after is not before:
        raise JourneyError('Saved backup consent changed after install-over in the owned app container')
    return after


def owned_process(args, log, env=None):
    return subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, env=env or clean_environment(), start_new_session=True)


def stop_group(process):
    end_group(process)
    process.wait()


def ps_comm(pid):
    """The comm of a running pid, or None when ps reports that the process is already gone.

    ps exits 1 with no output when no process matches the pid: a normal state for a process that
    exited between the checkpoint and the kill. A missing ps binary (OSError) or a real ps error
    (non-zero exit with diagnostics) still raises.
    """
    args = ['/bin/ps', '-ww', '-p', str(pid), '-o', 'comm=']
    result = subprocess.run(args, env=clean_environment(), capture_output=True, text=True)
    if result.returncode == 0:
        return result.stdout.strip() or None
    if result.returncode == 1 and not result.stdout.strip() and not result.stderr.strip():
        return None
    raise subprocess.CalledProcessError(result.returncode, args, output=result.stdout, stderr=result.stderr)


def simulator_entry(name):
    """The device record of a simulator name or UDID, or None when no such device exists anymore."""
    devices = json.loads(output(['xcrun', 'simctl', 'list', 'devices', '--json']))['devices']
    return next((d for runtime in devices.values() for d in runtime if d['udid'] == name or d['name'] == name), None)


def shutdown_simulator(name):
    """Shuts a case simulator down; a device that is already shut down or gone needs no shutdown."""
    try:
        command(['xcrun', 'simctl', 'shutdown', name])
    except subprocess.CalledProcessError:
        entry = simulator_entry(name)
        if entry is None or entry.get('state') == 'Shutdown':
            return  # Already shut down or deleted while the case ran: a normal state.
        raise


def delete_simulator(name):
    """Deletes a case simulator; a device that is already gone needs no deletion and is not an error."""
    try:
        command(['xcrun', 'simctl', 'delete', name])
    except subprocess.CalledProcessError:
        if simulator_entry(name) is None:
            return  # Already deleted while the case ran: a normal state.
        raise


def free_gib(path=Path.home()):
    return shutil.disk_usage(path).free / 2**30


class PartialSize(float):
    """The total of a tree that `du` could not read completely: a lower bound, not the size."""


# The six trees of the first rehearsals keep their 300 s; the four trees that #498 added have a smaller bound, so that
# one slow tree adds at most 60 s to a sample round.
TREE_TIMEOUT_SECONDS = 300
NEW_TREE_TIMEOUT_SECONDS = 60
TREE_TIMEOUTS = {'tmp': NEW_TREE_TIMEOUT_SECONDS, 'caches': NEW_TREE_TIMEOUT_SECONDS,
                 'logs': NEW_TREE_TIMEOUT_SECONDS, 'diagnostics': NEW_TREE_TIMEOUT_SECONDS}


def tree_gib(path, timeout=TREE_TIMEOUT_SECONDS):
    try:
        if not path.exists():
            return 0.0
        result = subprocess.run(['du', '-sk', str(path)], capture_output=True, text=True, timeout=timeout)
        size = int(result.stdout.split()[0]) / 2**20
    except (OSError, subprocess.TimeoutExpired, ValueError, IndexError):
        return float('nan')  # Unknown: no total, for example a root that the user cannot read.
    # A nonzero exit with a total (a readable tree with an unreadable part, or GNU du with an unreadable root) is
    # only a lower bound.
    return PartialSize(size) if result.returncode else size


def tree_label(size):
    return f'{size:.1f}' + (' partial' if isinstance(size, PartialSize) else '')


def swap_used_mib():
    # `sysctl vm.swapusage` prints "vm.swapusage: total = 2048.00M  used = 1.25M  free = 2046.75M  (encrypted)".
    # The C locale keeps the decimal point; Apple's sysctl honors LC_NUMERIC.
    try:
        result = subprocess.run(['sysctl', 'vm.swapusage'], capture_output=True, text=True, timeout=10,
                                env=dict(os.environ, LC_ALL='C'))
        if result.returncode:
            return float('nan')
        used, unit = re.search(r'used = ([0-9.]+)([MG])', result.stdout).groups()
        return float(used) * (1024 if unit == 'G' else 1)
    except (subprocess.TimeoutExpired, OSError, AttributeError, ValueError):
        return float('nan')


def runner_trees(path, root):
    home = Path.home()
    try:
        temporary = Path(tempfile.gettempdir())
    except Exception:  # gettempdir probes by creating files; no failure of it may stop the journey.
        temporary = None
    return {'evidence': path.parent, 'scratch': root / 'scratch', 'products': root / 'products',
            'simulators': home / 'Library/Developer/CoreSimulator/Devices',
            'simulator-logs': home / 'Library/Logs/CoreSimulator',
            'derived-data': home / 'Library/Developer/Xcode/DerivedData',
            # The free disk of a hosted iOS shard fell by about 0.9 GiB per case outside the trees above (#498).
            # #1008 attributes that fall: each case ends with `simctl delete` of its simulator, and macOS moves that
            # device's data into `Deleting-<uuid>` directories here that a system process empties asynchronously.
            # The journey itself keeps nothing in TMPDIR and must not remove these directories, because the system owns
            # them. A hosted runner under load emptied them too slowly (run 41098205915: `tmp` grew from 0 to
            # 8.6 GiB over the 24 cases of one shard); an idle local host empties them within minutes.
            # `logs` contains `simulator-logs`: do not add the two.
            'tmp': temporary, 'caches': home / 'Library/Caches', 'logs': home / 'Library/Logs',
            'diagnostics': Path('/var/db/diagnostics')}


def runner_sample_line(count, trees):
    line = (time.strftime('%H:%M:%S') + ' load ' + ' '.join(f'{value:.2f}' for value in os.getloadavg())
            + f' free {free_gib():.1f} GiB swap used {swap_used_mib():.0f} MiB')
    if count % 5 == 0:
        sizes = {name: float('nan') if tree is None else tree_gib(tree, TREE_TIMEOUTS.get(name, TREE_TIMEOUT_SECONDS))
                 for name, tree in trees.items()}
        line += ' |' + ''.join(f' {name} {tree_label(size)}' for name, size in sizes.items()) + ' GiB'
    return line


def sample_runner(path, root, interval=60):
    # Load, free disk and swap every minute, and the large trees every fifth minute, show what a slow or failed case
    # met. A hosted iOS shard ran out of disk (rehearsal 38181793360) without any record of what filled it.
    def sample():
        trees = runner_trees(path, root)
        for count in range(sys.maxsize):
            line = runner_sample_line(count, trees)
            try:
                with open(path, 'a') as log:
                    log.write(line + '\n')
            except OSError:
                return  # The evidence directory is gone or the disk is full; the journey reports the failure itself.
            time.sleep(interval)
    threading.Thread(target=sample, daemon=True).start()


class SigningIdentity:
    """One temporary identity signs both macOS installations. No release credential is used."""
    def __init__(self, root):
        self.directory = Path(tempfile.mkdtemp(prefix='upgrade-signing-', dir=root))
        self.keychain = self.directory / 'fixture.keychain-db'
        self.password = os.urandom(32).hex()
        self.created = False

    def secure_command(self, args, operation, env=None):
        result = subprocess.run(args, env=env or clean_environment(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if result.returncode:
            raise SetupError(f'Temporary signing identity: {operation} failed ({result.returncode})')

    def __enter__(self):
        try:
            config = self.directory / 'certificate.conf'
            config.write_text('[req]\ndistinguished_name=dn\nx509_extensions=signing\nprompt=no\n'
                              '[dn]\nCN=Encrypted Memories Upgrade Fixture\n[signing]\n'
                              'keyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n')
            self.secure_command(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                                 '-config', str(config), '-keyout', str(self.directory / 'key.pem'),
                                 '-out', str(self.directory / 'certificate.pem')], 'certificate creation')
            env = dict(clean_environment(), UPGRADE_SIGNING_PASSWORD=self.password)
            self.secure_command(['openssl', 'pkcs12', '-export', '-inkey', str(self.directory / 'key.pem'),
                                 '-in', str(self.directory / 'certificate.pem'), '-out', str(self.directory / 'identity.p12'),
                                 '-keypbe', 'PBE-SHA1-3DES', '-certpbe', 'PBE-SHA1-3DES', '-macalg', 'SHA1',
                                 '-passout', 'env:UPGRADE_SIGNING_PASSWORD'], 'identity export', env)
            self.secure_command(['security', 'create-keychain', '-p', self.password, str(self.keychain)], 'keychain creation')
            self.created = True
            self.secure_command(['security', 'unlock-keychain', '-p', self.password, str(self.keychain)], 'keychain unlock')
            self.secure_command(['security', 'import', str(self.directory / 'identity.p12'), '-k', str(self.keychain),
                                 '-P', self.password, '-T', '/usr/bin/codesign'], 'identity import')
            self.secure_command(['security', 'set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s',
                                 '-k', self.password, str(self.keychain)], 'signing access')
            identities = output(['security', 'find-identity', '-p', 'codesigning', str(self.keychain)])
            match = re.search(r'\b([A-F0-9]{40})\b', identities)
            if not match:
                raise SetupError('The temporary keychain contains no signing identity')
            self.identity = match[1]
            return self
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise

    def sign(self, app, entitlements=None):
        args = ['codesign', '--force', '--deep', '--sign', self.identity, '--keychain', str(self.keychain), '--timestamp=none']
        if entitlements:
            args += ['--entitlements', str(entitlements)]
        command(args + [str(app)])
        command(['codesign', '--verify', '--deep', '--strict', str(app)])

    def __exit__(self, exc_type, *_):
        try:
            if self.created:
                self.secure_command(['security', 'delete-keychain', str(self.keychain)], 'keychain removal')
        except JourneyError as error:
            if exc_type is None:
                raise
            summary(str(error))
        finally:
            shutil.rmtree(self.directory)



def simulator_target():
    expected, device = requested_ios_runtime()
    runtime = installed_ios_runtime(expected, device)
    types = json.loads(output(['xcrun', 'simctl', 'list', 'devicetypes', '--json']))['devicetypes']
    supported = {t['name'] for t in runtime.get('supportedDeviceTypes', [])}
    names = [d['name'] for d in types if standard_iphone(d['name']) and (not supported or d['name'] in supported)]
    name = max(names, key=iphone_rank, default=device)
    matches = [d for d in types if d['name'] == name]
    if len(matches) != 1:
        raise SetupError(f'Expected one Simulator device type {name}, found {len(matches)}')
    return matches[0]['identifier'], runtime


class InstalledApp:
    def __init__(self, platform, directory, signer=None):
        self.platform = platform
        self.directory = directory
        self.signer = signer
        self.launch_arguments = []
        self.case_id = uuid.uuid4().hex
        self.simulator = None
        self.app_log = None
        if platform == 'iOS':
            device_type, runtime = simulator_target()
            self.simulator = output(['xcrun', 'simctl', 'create', 'EncryptedMemoriesUpgrade-' + self.case_id, device_type, runtime['bundlePath']])
            try:
                (directory / 'simulator.txt').write_text(self.simulator + '\n')
                (directory / 'simulator-runtime.json').write_text(json.dumps(runtime) + '\n')
                print('Owned iOS Simulator runtime: ' + runtime['identifier'] + ' (' + runtime['version'] + ', build '
                      + runtime['buildversion'] + ')', flush=True)
                print('Owned iOS Simulator: ' + self.simulator, flush=True)
                try:
                    command(['xcrun', 'simctl', 'boot', self.simulator])
                    command(['xcrun', 'simctl', 'bootstatus', self.simulator, '-b'])
                except subprocess.CalledProcessError as error:
                    raise StartupFailure(f'Simulator boot failed ({error.returncode})') from error
                verify_booted_runtime(self.simulator, runtime)
            except BaseException:
                try:
                    self.close()
                except (subprocess.CalledProcessError, OSError) as error:
                    summary(f'Owned Simulator cleanup failed: {error}')
                raise

    @property
    def destination(self):
        return 'platform=iOS Simulator,id=' + self.simulator if self.simulator else 'platform=macOS'

    def stream_app_log(self, app):
        # The app's own system log explains a failing case, for example a crash before the UI test acts.
        if self.app_log:
            return
        if self.simulator:
            stream = ['xcrun', 'simctl', 'spawn', self.simulator, 'log', 'stream', '--style', 'compact',
                      '--predicate', f'process == "{self.executable}"']
        else:
            stream = ['/usr/bin/log', 'stream', '--style', 'compact', '--predicate', f'processImagePath BEGINSWITH "{self.installed}/"']
        self.app_log_file = open(self.directory / 'app.log', 'w')
        self.app_log = owned_process(stream, self.app_log_file)

    def install(self, app):
        if self.simulator:
            # This always installs over the existing app. The upgrade phase never uninstalls or erases it.
            command(['xcrun', 'simctl', 'install', self.simulator, str(app)])
            # The name of the installed version, for the log filter of the first install and for messages about its process.
            self.executable = plistlib.loads((app / 'Info.plist').read_bytes())['CFBundleExecutable']
        else:
            self.installed = self.directory / 'installed.app'
            if self.installed.exists():
                shutil.rmtree(self.installed)  # Only the owned executable bundle, never its persisted data.
            shutil.copytree(app, self.installed, symlinks=True)
            entitlements = self.directory / 'fixture-entitlements.plist'
            entitlements.write_bytes(plistlib.dumps({
                'com.apple.security.app-sandbox': True, 'com.apple.security.network.client': True,
                'com.apple.security.files.user-selected.read-write': True,
                'com.apple.security.personal-information.photos-library': True}))
            self.signer.sign(self.installed, entitlements)
        self.stream_app_log(app)

    def verify_metadata(self, release, phase, source_commit=None):
        bundle = Path(output(['xcrun', 'simctl', 'get_app_container', self.simulator, BUNDLE, 'app'])) if self.simulator else self.installed
        actual = verify_bundle_metadata(bundle, self.platform, release, 'installed ' + phase)
        (self.directory / (phase + '-bundle.json')).write_text(json.dumps({
            'expected': release, 'source_commit': source_commit, 'installed': actual}, indent=2) + '\n')
        summary(f'{self.platform} {phase} bundle: {release["tag"]}, version {actual["CFBundleShortVersionString"]}, build {actual["CFBundleVersion"]}')

    @property
    def preferences_path(self):
        if self.simulator:
            container = Path(output(['xcrun', 'simctl', 'get_app_container', self.simulator, BUNDLE, 'data']))
        else:
            container = Path.home() / 'Library/Containers' / BUNDLE / 'Data'
        return container / 'Library/Preferences' / (BUNDLE + '.plist')

    def launch(self, server, seed=False):
        args = ['-EncryptedMemoriesUITestFixture', '-EncryptedMemoriesUpgradeServer', server.url,
                '-EncryptedMemoriesUpgradeCase', self.case_id,
                '-AppleLanguages', '(en)', '-AppleLocale', 'en_US']
        if seed:
            args += ['-EncryptedMemoriesUpgradeSeed']
        if self.simulator:
            result = output(['xcrun', 'simctl', 'launch', self.simulator, BUNDLE] + args)
            self.app_pid = int(result.rsplit(':', 1)[1].strip())
        else:
            # XCTest owns the LaunchServices start and passes these arguments to that exact app.
            self.launch_arguments = args

    def ended_reason(self):
        """Describe the app that simctl launched when its process is gone; None while it runs or when XCTest owns the launch."""
        if not self.simulator or not hasattr(self, 'app_pid'):
            return None
        if subprocess.run(['/bin/ps', '-p', str(self.app_pid)], stdout=subprocess.DEVNULL).returncode == 0:
            return None
        try:
            lines = (self.directory / 'app.log').read_text(errors='replace').splitlines()[-5:]
        except OSError:
            lines = []
        return (f'The app process {self.app_pid} ({self.executable}) is no longer running; if it ended before activate(), XCTest '
                'starts it again without the fixture arguments. Last app log lines: ' + (' | '.join(lines) or 'none'))

    def require_running(self):
        reason = self.ended_reason()
        if reason:
            raise JourneyError(reason)

    def explain(self, message):
        """Append the ended app to a failure message, so the cause is named next to the original failure."""
        reason = self.ended_reason()
        return f'{message}; {reason}' if reason else message

    def macos_app_pid(self):
        if not hasattr(self, 'installed'):
            return None
        info = plistlib.loads((self.installed / 'Contents/Info.plist').read_bytes())
        binary = str(self.installed / 'Contents/MacOS' / info['CFBundleExecutable'])
        matches = []
        for line in output(['/bin/ps', '-axo', 'pid=,comm=']).splitlines():
            fields = line.strip().split(None, 1)
            if len(fields) == 2 and fields[1] == binary:
                matches.append(int(fields[0]))
        if len(matches) > 1:
            raise SetupError('Multiple processes use the exact owned macOS app bundle')
        return matches[0] if matches else None

    def kill_app(self):
        if self.simulator:
            # simctl launch reports a host PID. Check its exact device-owned executable before SIGKILL.
            bundle = output(['xcrun', 'simctl', 'get_app_container', self.simulator, BUNDLE, 'app'])
            executable = ps_comm(self.app_pid)
            if executable is None:
                return  # The app already exited after the checkpoint; there is nothing to kill.
            if not executable.startswith(bundle + '/'):
                raise SetupError('Refusing to kill a process outside the owned Simulator app bundle')
            try:
                os.kill(self.app_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # It exited between the ps read and the kill; the checkpoint already proved the point.
        else:
            app_pid = self.macos_app_pid()
            if app_pid is None:
                return  # The old macOS app already exited after the checkpoint; there is nothing to kill.
            try:
                os.kill(app_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # It exited between the ps scan and the kill; the checkpoint already proved the point.

    def close(self):
        if self.app_log:
            stop_group(self.app_log)
            self.app_log_file.close()
            self.app_log = None
        if self.simulator:
            simulator = self.simulator
            self.simulator = None
            try:
                shutdown_simulator(simulator)
            finally:
                delete_simulator(simulator)
        else:
            app_pid = self.macos_app_pid()
            if app_pid is not None:
                try:
                    os.kill(app_pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass  # The app exited on its own during cleanup; nothing to terminate.


def ui_run(runner, destination, point, phase, evidence, app_path=None, launch_arguments=None):
    def resolve(value):
        if isinstance(value, str):
            return value.replace('__TESTROOT__', str(runner.parent))
        if isinstance(value, dict):
            return {key: resolve(item) for key, item in value.items()}
        if isinstance(value, list):
            return [resolve(item) for item in value]
        return value
    payload = resolve(plistlib.loads(runner.read_bytes()))
    def configure(value):
        if isinstance(value, dict):
            if value.get('IsUITestBundle'):
                if phase == 'prepare' and destination.startswith('platform=iOS Simulator,'):
                    # XCTest's automatic recording ended at the kill point, and SimRenderServer crashed in both runs at that moment.
                    value['PreferredScreenCaptureFormat'] = 'screenshots'
                value.setdefault('EnvironmentVariables', {}).update(
                    UPGRADE_POINT=point, UPGRADE_PHASE=phase, UPGRADE_APP_PATH=str(app_path or ''),
                    UPGRADE_APP_ARGUMENTS=json.dumps(launch_arguments or []),
                    DEVELOPER_DIR=os.environ.get('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer'))
            for item in value.values():
                configure(item)
        elif isinstance(value, list):
            for item in value:
                configure(item)
    configure(payload)
    configured = evidence / (phase + '.xctestrun')
    configured.write_bytes(plistlib.dumps(payload))
    log = open(evidence / (phase + '-ui.log'), 'w')
    process = owned_process(['xcrun', 'xcodebuild', 'test-without-building', '-xctestrun', str(configured),
                             '-destination', destination, '-parallel-testing-enabled', 'NO',
                             '-resultBundlePath', str(evidence / (phase + '.xcresult'))], log)
    return process, log


def require_clean_startup_log(log, label):
    if not log.is_file():
        raise SetupError(f'{label}: missing XCTest log')
    if re.search(r"Test Case ['\"]|: error: |XCTAssert", log.read_text(errors='replace')):
        raise JourneyError(f'{label}: XCTest reported a failure before startup completed')


def wait_ui_test_start(process, log, label, reached=None, timeout=UI_STARTUP_SECONDS, app_check=None):
    """Return the seconds until XCTest started a test case, the run exited, or the app reached its checkpoint.

    `app_check` raises as soon as the app that the host launched has ended."""
    started = time.monotonic()
    event = 'exited'
    while process.poll() is None:
        if app_check is not None:
            try:
                app_check()
            except JourneyError as error:
                raise JourneyError(f'{label}: {error}') from error
        if reached is not None and reached.is_set():
            event = 'reached its checkpoint'
            break
        if log.exists() and UI_TEST_STARTED.search(log.read_text(errors='replace')):
            event = 'started its first test case'
            break
        if time.monotonic() - started >= timeout:
            require_clean_startup_log(log, label)
            raise StartupFailure(f'{label}: xcodebuild did not start the UI test within {timeout} s', startup_log=log)
        time.sleep(0.5)
    elapsed = round(time.monotonic() - started)
    print(f'{label}: the UI run {event} after {elapsed} s', flush=True)
    return elapsed


def ui_result_children(result, retry, outcome, suite, *path):
    """A slow read repeats on the same bundle. Never repeat a test to recover its result."""
    while True:
        try:
            tree = json.loads(subprocess.check_output(
                ['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', str(result)],
                env=clean_environment(), text=True, timeout=60))
            break
        except subprocess.TimeoutExpired:
            retry.consume(f'xcresulttool timed out reading {result.name}')
    nodes = tree['testNodes']
    for kind, name in [('Test Plan', 'UpgradeJourney'), ('UI test bundle', 'UpgradeJourneyUITests'),
                       ('Test Suite', suite), *path]:
        if (not isinstance(nodes, list) or len(nodes) != 1 or nodes[0]['nodeType'] != kind
                or nodes[0]['name'] != name or nodes[0]['result'] != outcome):
            raise ValueError(f'Expected a single {kind} named {name} with result {outcome}')
        nodes = nodes[0]['children']
    if not isinstance(nodes, list):
        raise ValueError('Missing test results')
    return nodes


def require_installed_journey(result, retry):
    """A successful helper test or a skipped journey can also give xcodebuild exit code zero."""
    try:
        cases = ui_result_children(result, retry, 'Passed', 'UpgradeJourneyUITests')
        if any(case['nodeType'] != 'Test Case' or case['result'] != 'Passed' for case in cases):
            raise ValueError('The suite contains an incomplete or failed test')
        journeys = [case for case in cases if case['nodeIdentifier'] == 'UpgradeJourneyUITests/testInstalledAppJourney()']
        if len(journeys) != 1 or journeys[0]['name'] != 'testInstalledAppJourney()':
            raise ValueError('Expected exactly one installed app journey')
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        raise UnconfirmedResult(f'{retry.label}: cannot confirm testInstalledAppJourney in {result}: {error}') from error


def check_ui_failure(code, app, platform, case, phase, retry):
    """Require the same pre-test failure in the complete log and the result bundle."""
    if platform != 'iOS' or code != 65:
        return
    try:
        text = (case / f'{phase}-ui.log').read_text()
        if re.search(r"Test Case ['\"]|XCTAssert|: error: ", text):
            return
        for domain, reason in AX_FAILURES.items():
            failure = f'The test runner failed to initialize for UI testing. (Underlying Error: {reason})'
            terminal = re.search(
                r'^Testing failed:\n[ \t]+(UpgradeJourneyUITests-Runner \((\d+)\) encountered an error) '
                rf'\({re.escape(failure)}\)\n\s*\*\* TEST EXECUTE FAILED \*\*(?:\s*Testing started)?\s*\Z',
                text, re.M)
            if terminal and re.search(r'UpgradeJourneyUITests-Runner\[' + terminal[2] + r':\d+\] \[Default\] '
                                      rf'Failed to initialize for UI testing: Error Domain={re.escape(domain)} "{re.escape(reason)}"', text):
                nodes = ui_result_children(case / f'{phase}.xcresult', retry, 'Failed', 'System Failures',
                                           ('Test Case', terminal[1]))
                if nodes == [{'nodeType': 'Failure Message', 'name': failure}]:
                    app.require_running()
                    raise StartupFailure(f'{phase}: {reason}')
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return  # Incomplete evidence leaves the original failure in force.


def run_with_retry(case, label, execute):
    retry = CaseRetry(label)
    while True:
        case.mkdir(parents=True)
        try:
            return execute(case, retry)
        except StartupFailure as error:
            # A test can start or fail between the last startup check and shutdown.
            if (log := error.startup_log) is not None:
                require_clean_startup_log(log, label)
            retry.consume(error)
            case = case.with_name(case.name + '-attempt-2')


def verify_ui(runner, app, platform, point, case, retry):
    process, log = ui_run(runner, app.destination, point, 'verify', case,
                          getattr(app, 'installed', None), app.launch_arguments)
    try:
        startup = wait_ui_test_start(process, case / 'verify-ui.log', f'{retry.label} verification',
                                     app_check=app.require_running)
        code = process.wait(timeout=VERIFICATION_SECONDS)
    except subprocess.TimeoutExpired as error:
        raise JourneyError(app.explain(f'{retry.label}: UI verification timed out')) from error
    finally:
        stop_group(process)
        log.close()
    if code:
        check_ui_failure(code, app, platform, case, 'verify', retry)
        raise JourneyError(app.explain(f'{retry.label}: UI verification failed ({code})'))
    require_installed_journey(case / 'verify.xcresult', retry)
    return startup


def verify_macos_host(expected_os, actual_os):
    if actual_os.split('.')[0] != expected_os:
        raise SetupError(f'The macOS host {actual_os} does not match the requested OS {expected_os}')


def main():
    if sys.argv[1:] in (['--check-runtime'], ['--probe-runtime']):
        expected, device = requested_ios_runtime()
        try:
            runtime = installed_ios_runtime(expected, device)
        except NoCompatibleRuntime as error:
            if sys.argv[1] == '--check-runtime':
                raise
            # Only a successful query with no matching runtime permits the workflow to download one.
            print(str(error), file=sys.stderr)
            raise SystemExit(os.EX_UNAVAILABLE)
        print(f"iOS Simulator runtime: {runtime['identifier']} (iOS {runtime['version']}, build {runtime['buildversion']}), "
              f"device {device}", flush=True)
        return
    if sys.argv[1:] == ['--list-points']:
        # The one list of interruption points. The release workflow builds its job matrix from this output.
        print(' '.join(POINTS))
        return
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--repo', type=Path, required=True)
    parser.add_argument('--automation', type=Path, required=True)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--target', required=True)
    parser.add_argument('--sources', nargs='+', required=True)
    parser.add_argument('--platform', choices=['iOS', 'macOS'], required=True)
    parser.add_argument('--points', nargs='+', choices=POINTS, default=POINTS)
    parser.add_argument('--working-copy', action='store_true')
    parser.add_argument('--allow-macos-desktop', action='store_true',
                        help='Let XCTest use the foreground mouse and keyboard on a dedicated Mac for this run')
    parser.add_argument('--release-tag', default=os.environ.get('UPGRADE_RELEASE_TAG'),
                        help='Published metadata for the candidate; required when its commit has no unique tag')
    args = parser.parse_args()
    hosted_mac = (os.environ.get('GITHUB_ACTIONS') == 'true' and
                  os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted' and os.environ.get('RUNNER_OS') == 'macOS')
    if args.platform == 'macOS' and not (hosted_mac or args.allow_macos_desktop):
        parser.error('macOS UI tests control the foreground mouse and keyboard. Use the GitHub-hosted Mac. '
                     'Only pass --allow-macos-desktop on a dedicated desktop reserved for this run.')
    expected_os = os.environ.get('UPGRADE_OS')
    if args.platform == 'macOS' and expected_os is not None:
        verify_macos_host(expected_os, output(['sw_vers', '-productVersion']))
    toolchain = output(['xcodebuild', '-version'])
    summary('Xcode toolchain: ' + toolchain.replace('\n', '; '))
    summary('Listen backlog limit kern.ipc.somaxconn: ' + output(['sysctl', '-n', 'kern.ipc.somaxconn']))
    if args.platform == 'macOS':
        command(['xcrun', 'swift', str(args.automation / 'scripts/upgrade-test/metal_devices.swift')])
    summary(CONSENT_LIMITATION)
    summary(LIMITATION)
    summary(METADATA_SCOPE)
    for path in [args.root / 'scratch', args.root / 'evidence']:
        path.mkdir(parents=True, exist_ok=True)
    sys.path.insert(0, str(args.automation / '.github/scripts'))
    from keychain_entitlements import compare_groups, snapshot
    stable = [tag for tag in args.sources if re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag)]
    if not stable:
        raise SetupError('No supported stable upgrade source was selected')
    previous = max(stable, key=lambda tag: tuple(map(int, tag[1:].split('.'))))
    compare_groups(snapshot(args.repo, previous),
                   snapshot(args.repo, None if args.working_copy else args.target))
    summary(f'Keychain access groups match {previous} (macOS and iOS).')
    metadata = release_metadata(args.repo, args.automation, args.release_tag or args.target)
    if args.working_copy:
        summary(f'Local working-copy rehearsal uses published metadata from {metadata["tag"]}; its source changes are not a shipping artifact.')
    current = build_app(args.repo, args.automation, args.target, args.platform, args.root,
                        historical=False, working_copy=args.working_copy, metadata=metadata)
    source = current.source
    if source is None:
        raise SetupError('The current build has no source for its UI runner')
    predecessors = {tag: build_app(args.repo, args.automation, tag, args.platform, args.root, candidate_source=source)
                    for tag in args.sources}
    # Build the standalone UI runner from the current release, without an app dependency.
    # Replace the whole directory so a cached source cannot keep a removed or renamed UI-test file.
    shutil.rmtree(source / 'UpgradeUITests', ignore_errors=True)
    shutil.copytree(args.automation / 'scripts/upgrade-test/UITests', source / 'UpgradeUITests')
    dd = source.parent / 'build/DerivedData.noindex'
    sdk = 'iphonesimulator' if args.platform == 'iOS' else 'macosx'
    command(['xcrun', 'xcodebuild', 'build-for-testing', '-project', 'EncryptedMemories.xcodeproj',
             '-scheme', 'UpgradeJourney', '-configuration', 'Release', '-sdk', sdk,
             '-destination', 'generic/platform=iOS Simulator' if args.platform == 'iOS' else 'platform=macOS',
             '-derivedDataPath', str(dd),
             '-clonedSourcePackagesDirPath', str(source.parent / 'build/SourcePackages.noindex'),
             '-packageCachePath', str(source.parent / 'build/XcodePackageCache.noindex'),
             '-disableAutomaticPackageResolution', '-onlyUsePackageVersionsFromResolvedFile',
             'CODE_SIGN_IDENTITY=-', 'ENABLE_HARDENED_RUNTIME=NO',
             'ARCHS=' + output(['uname', '-m']), 'ONLY_ACTIVE_ARCH=YES'], cwd=source)
    runners = list((dd / 'Build/Products').glob('*.xctestrun'))
    if len(runners) != 1:
        raise SetupError('Expected exactly one standalone UI runner')
    runner = runners[0]
    signer = SigningIdentity(args.root) if args.platform == 'macOS' else None
    if signer:
        signer.__enter__()
    evidence_root = args.root / 'evidence' / uuid.uuid4().hex
    try:
        evidence_root.mkdir(parents=True)
        (evidence_root / 'toolchain.json').write_text(json.dumps({
            'xcode': toolchain, 'platform': args.platform, 'target': args.target}) + '\n')
        (evidence_root / 'build-metadata.json').write_text(json.dumps({
            name: {'source_commit': build.commit, 'release': build.metadata,
                   'built': verify_bundle_metadata(build.app, args.platform, build.metadata, 'built evidence')}
            for name, build in [('candidate', current), *predecessors.items()]}, indent=2) + '\n')
        print(f'Free disk after the builds: {free_gib():.1f} GiB', flush=True)
        sample_runner(evidence_root / 'runner-load.log', args.root)

        def execute(tag, point):
            case = evidence_root / args.platform / tag / point
            run_with_retry(case, f'{tag} / {point}', lambda path, retry: run_case(tag, point, path, retry))

        def run_case(tag, point, case, retry):
            timing = {'started': time.strftime('%H:%M:%S')}
            case_started = time.monotonic()
            passed = False
            with FixtureServer(case, point) as server:
                app = InstalledApp(args.platform, case, signer)
                preparing, prepare_log = None, None
                try:
                    app.install(predecessors[tag].app)
                    app.verify_metadata(predecessors[tag].metadata, 'old', predecessors[tag].commit)
                    app.launch(server, seed=True)
                    preparing, prepare_log = ui_run(runner, app.destination, point, 'prepare', case, getattr(app, 'installed', None), app.launch_arguments)
                    timing['prepare_ui_startup_s'] = wait_ui_test_start(
                        preparing, case / 'prepare-ui.log', f'{tag} / {point} preparation', server.reached,
                        app_check=app.require_running)
                    # The consent wait below also ends within this budget, before the server releases its held checkpoint.
                    preparation_deadline = time.monotonic() + PREPARATION_SECONDS
                    try:
                        server.wait_checkpoint(timeout=max(0, preparation_deadline - time.monotonic()), preparing=preparing)
                    except JourneyError as error:
                        check_ui_failure(preparing.poll(), app, args.platform, case, 'prepare', retry)
                        raise JourneyError(app.explain(str(error))) from error
                    saved_consent = None
                    consent_evidence = {}
                    if point.startswith('backup.'):
                        saved_consent = wait_saved_backup_consent(app.preferences_path, preparation_deadline)
                        consent_evidence['before_kill'] = saved_consent
                        (case / 'backup-consent.json').write_text(json.dumps(consent_evidence) + '\n')
                    app.kill_app()
                    stop_group(preparing)
                    preparing = None
                    prepare_log.close()
                    server.begin_upgrade()
                    app.install(current.app)
                    app.verify_metadata(current.metadata, 'new', current.commit)
                    if saved_consent is not None:
                        consent_evidence['after_install_over'] = verify_saved_backup_consent(app.preferences_path, saved_consent)
                        (case / 'backup-consent.json').write_text(json.dumps(consent_evidence) + '\n')
                    app.launch(server)
                    timing['verify_ui_startup_s'] = verify_ui(
                        runner, app, args.platform, point, case, retry)
                    if point.startswith('backup.'):
                        consent_evidence['after_ui_verification'] = verify_saved_backup_consent(app.preferences_path, saved_consent)
                        (case / 'backup-consent.json').write_text(json.dumps(consent_evidence) + '\n')
                        server.verify_uploads()
                    if point == 'model.partial':
                        server.verify_model_resume()
                    if not any(r['phase'] == 'new' and r['path'] == '/checkpoint/session.loaded' for r in server.requests):
                        raise JourneyError(f'{tag} / {point}: the replacement app did not load the saved session')
                    if any(r['path'] == '/checkpoint/network.denied' for r in server.requests):
                        raise JourneyError(f'{tag} / {point}: the app attempted an external request')
                    summary(f'PASS {args.platform}: {tag} → {args.target}, {point}')
                    passed = True
                finally:
                    try:
                        if preparing:
                            stop_group(preparing)
                    finally:
                        if prepare_log is not None:
                            prepare_log.close()
                        app.close()
                    timing['case_s'] = round(time.monotonic() - case_started)
                    timing['free_gib'] = round(free_gib(), 1)
                    print(f'{tag} / {point}: case took {timing["case_s"]} s, free disk {timing["free_gib"]} GiB', flush=True)
                    (case / 'timing.json').write_text(json.dumps(timing) + '\n')
                    if passed:
                        # Only a failing case keeps its app log; a full gate would otherwise retain hundreds of megabytes.
                        (case / 'app.log').unlink(missing_ok=True)
        run_cases(args.sources, args.points, execute)
    finally:
        if signer:
            signer.__exit__(*sys.exc_info())


# CI cancellation must unwind the owned UI/app groups and temporary signing material.
def terminate(signum, _frame):
    # Keep caught handlers during unwind; exec resets them for cleanup subprocesses.
    # SIG_IGN would also disable termination in those subprocesses.
    signal.signal(signal.SIGTERM, lambda *_: None)
    signal.signal(signal.SIGINT, lambda *_: None)
    raise SystemExit(128 + signum)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGINT, terminate)
    try:
        main()
    except (JourneyError, subprocess.SubprocessError, OSError, ValueError, KeyError) as error:
        kind = error.kind if isinstance(error, JourneyError) else 'command or data error'
        summary(f'**Upgrade check failed ({kind}):** {error}')
        raise SystemExit(1)
