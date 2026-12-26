"""The prepare step of the ML release workflows runs under the macOS runner's /bin/bash 3.2 with `set -u`."""

from __future__ import annotations

import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"

# Prints the `run` block of one named step as JSON.
EXTRACT_STEP = r'''
workflow = YAML.load_file(ARGV.fetch(0))
step = workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps", []) }.find { |s| s["name"] == ARGV.fetch(1) }
abort "step not found" unless step
puts JSON.generate(step.fetch("run"))
'''

# Records the arguments of the first call and stops the step there.
XCRUN_STUB = """#!/bin/bash
printf '%s\\n' "$@" > "$XCRUN_ARGUMENTS"
exit 3
"""


def run_block(workflow: str, step: str) -> str:
    result = subprocess.run(
        ["ruby", "-ryaml", "-rjson", "-e", EXTRACT_STEP, str(WORKFLOWS / workflow), step],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)


class MLReleasePrepareStepTests(unittest.TestCase):
    def test_conversion_refuses_existing_or_overlapping_output(self) -> None:
        converter = runpy.run_path(str(ROOT / "Tools/MLModels/SFace/convert_sface.py"))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "work"
            source.mkdir()
            (root / "distribution").mkdir()
            sentinel = root / "distribution" / "keep"
            sentinel.write_bytes(b"keep")
            for name in converter["SOURCE_SHA256"]:
                path = source / name
                path.write_bytes(b"fixture")
                converter["SOURCE_SHA256"][name] = converter["sha256"](path)
            alias = root / "alias"
            alias.symlink_to(source)
            empty = root / "empty"
            empty.mkdir()
            for output in (root, empty, source, source / "nested", alias / "nested"):
                with self.subTest(output=output), self.assertRaises((FileExistsError, ValueError)):
                    converter["convert"](source, output)
            self.assertEqual(sentinel.read_bytes(), b"keep")
            self.assertEqual((source / "LICENSE").read_bytes(), b"fixture")
            self.assertFalse((source / "nested").exists())
            self.assertFalse(any(empty.iterdir()))

    def test_a_candidate_with_only_ml_features_and_no_previous_pair_reaches_the_release_tool(self) -> None:
        cases = [
            ("ml-model-release.yml", "Prepare and verify signed release", {"MODEL_BUCKET": "bucket", "MODEL_BASE_URL": "https://example.invalid/models/"}),
            ("ml-model-preview.yml", "Prepare and verify preview catalog pair", {"ML_MODEL_PREVIEW_R2_BUCKET": "bucket", "ML_MODEL_PREVIEW_BASE_URL": "https://example.invalid/models/"}),
        ]
        for workflow, step, variables in cases:
            with self.subTest(workflow=workflow), tempfile.TemporaryDirectory() as directory:
                temp = Path(directory)
                candidate = temp / "candidate"
                (candidate / "models").mkdir(parents=True)
                (candidate / "ml-features.json").write_text("{}", encoding="utf-8")
                # An empty file is the state with no previous pair (V1-only migration starts from it too).
                for name in ("previous-arguments", "preview-previous-arguments"):
                    (temp / name).write_bytes(b"")
                stubs = temp / "bin"
                stubs.mkdir()
                (stubs / "xcrun").write_text(XCRUN_STUB, encoding="utf-8")
                (stubs / "xcrun").chmod(0o755)
                arguments = temp / "xcrun-arguments"
                environment = {
                    "PATH": f"{stubs}:/usr/bin:/bin",
                    "RUNNER_TEMP": str(temp),
                    "CANDIDATE_ROOT": str(candidate),
                    "RELEASE_ROOT": str(temp / "release"),
                    "RELEASE_COMMIT": "0" * 40,
                    "RELEASED_AT": "2026-12-08T00:00:00Z",
                    "CATALOG_SEQUENCE": "1",
                    "GITHUB_EVENT_NAME": "release",
                    "GITHUB_OUTPUT": str(temp / "output"),
                    "XCRUN_ARGUMENTS": str(arguments),
                    **variables,
                }
                result = subprocess.run(
                    ["/bin/bash", "-c", run_block(workflow, step)],
                    env=environment,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 3, result.stderr)
                passed = arguments.read_text(encoding="utf-8").splitlines()
                self.assertEqual(passed[-2:], ["--ml-features", str(candidate / "ml-features.json")])
                self.assertNotIn("--allow-unchanged-candidate", passed)


if __name__ == "__main__":
    unittest.main()
