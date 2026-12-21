#!/usr/bin/env python3
"""Check the exported Simulator runtime and its recorded build."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / 'scripts/upgrade-test'))
import runtime_pin


class RuntimePinTests(unittest.TestCase):
    @staticmethod
    def export(scratch, version='26.5', build='23F77', images=1, bundles=1):
        directory = Path(scratch) / 'export'
        for number in range(bundles):
            bundle = directory / f'runtime{number}.exportedBundle' / 'Restore'
            bundle.mkdir(parents=True)
            for index in range(images):
                (bundle / f'runtime{index}.dmg').write_bytes(b'image-' + build.encode())
            (bundle.parent / 'ExportedMetadata.plist').write_bytes(plistlib.dumps({'MobileAssetProperties': {
                'SimulatorVersion': version, 'Build': build}}))
        return directory

    def test_the_exported_runtime_of_the_pinned_version_is_accepted_whatever_its_build(self):
        for build in ('23F73', '23F77', '23F99', '24B114', 'ANY'):
            with tempfile.TemporaryDirectory() as scratch:
                image, exported = runtime_pin.select_image(self.export(scratch, build=build), {'version': '26.5', 'major': '26'})
                self.assertEqual((image.read_bytes(), exported), (b'image-' + build.encode(), build))

    def test_an_exported_runtime_of_another_version_or_a_broken_export_fails(self):
        expected = {'version': '26.5', 'major': '26'}
        for arguments, message in (({'version': '27.0'}, 'is not the pinned version 26.5'),
                                   ({'version': '26.4'}, 'is not the pinned version 26.5'),
                                   ({'images': 2}, 'exactly one Simulator runtime image'),
                                   ({'bundles': 2}, 'exactly one exported Simulator runtime bundle')):
            with self.subTest(arguments), tempfile.TemporaryDirectory() as scratch:
                with self.assertRaisesRegex(ValueError, message):
                    runtime_pin.select_image(self.export(scratch, **arguments), expected)

    def test_the_command_reports_the_exported_build_to_the_log_and_the_job_summary(self):
        with tempfile.TemporaryDirectory() as scratch:
            summary = Path(scratch) / 'summary'
            environment = {**os.environ, 'UPGRADE_RUNTIME_VERSION': '26.5', 'GITHUB_STEP_SUMMARY': str(summary)}
            done = subprocess.run([sys.executable, str(REPO / 'scripts/upgrade-test/runtime_pin.py'),
                                   str(self.export(scratch, build='23F99'))], capture_output=True, text=True, env=environment)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertTrue(done.stdout.strip().endswith('.dmg'))
            self.assertIn('Exported iOS Simulator runtime 26.5, build 23F99', done.stderr)
            self.assertIn('build 23F99', summary.read_text())
            wrong = subprocess.run([sys.executable, str(REPO / 'scripts/upgrade-test/runtime_pin.py'),
                                    str(self.export(Path(scratch) / 'other', version='27.0'))], capture_output=True, text=True, env=environment)
            self.assertNotEqual(wrong.returncode, 0)

    def test_the_requested_runtime_is_a_version_from_the_environment_or_the_newest_runtime_configuration(self):
        self.assertEqual(runtime_pin.requested_runtime({'UPGRADE_RUNTIME_VERSION': '26.5'}), {'version': '26.5', 'major': '26'})
        # A build in the environment has no part in the pin.
        self.assertEqual(runtime_pin.requested_runtime({'UPGRADE_RUNTIME_VERSION': '27.2', 'UPGRADE_RUNTIME_BUILD': 'X'}),
                         {'version': '27.2', 'major': '27'})
        self.assertIsNone(runtime_pin.requested_runtime({}))
        for invalid in ('27', 'latest', '27.2.1', '', '27.x'):
            with self.subTest(invalid), self.assertRaisesRegex(ValueError, 'major.minor version'):
                runtime_pin.requested_runtime({'UPGRADE_RUNTIME_VERSION': invalid})

if __name__ == '__main__':
    unittest.main()
