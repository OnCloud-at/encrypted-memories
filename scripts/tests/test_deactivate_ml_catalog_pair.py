"""The deactivation proves the root catalog-v1, removes only the active pointer, and proves the root again."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "deactivate-ml-catalog-pair.sh"
CATALOG_ROOT = "https://models.example.test/"

# Serves objects from FAKE_REMOTE: the body for an existing file, HTTP 404 otherwise.
FAKE_CURL = """#!/usr/bin/env python3
import os, shutil, sys
arguments = sys.argv[1:]
output = arguments[arguments.index("--output") + 1]
key = arguments[-1].split("?", 1)[0].removeprefix(os.environ["FAKE_CATALOG_ROOT"])
source = os.path.join(os.environ["FAKE_REMOTE"], key)
if os.path.isfile(source):
    shutil.copyfile(source, output)
    sys.stdout.write("200")
else:
    open(output, "wb").close()
    sys.stdout.write("404")
"""

# Records each call. A DELETE removes the object unless FAKE_R2_KEEPS_OBJECTS is set.
FAKE_R2 = """import os, sys
method, bucket, key = sys.argv[1:4]
with open(os.environ["FAKE_R2_LOG"], "a") as log:
    log.write(f"{method} {bucket} {key}\\n")
if method == "DELETE" and not os.environ.get("FAKE_R2_KEEPS_OBJECTS"):
    os.remove(os.path.join(os.environ["FAKE_REMOTE"], key))
"""


class DeactivateCatalogPairTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        base = Path(self.directory.name)
        self.remote = base / "remote"
        tools = base / "bin"
        self.remote.mkdir()
        tools.mkdir()
        (tools / "curl").write_text(FAKE_CURL, encoding="utf-8")
        (tools / "curl").chmod(0o755)
        self.fake_r2 = base / "fake_r2_request.py"
        self.fake_r2.write_text(FAKE_R2, encoding="utf-8")
        self.log = base / "r2.log"
        self.root_v1 = b'{"models":[],"schemaVersion":1}\n'
        objects = {
            "catalog-v1.json": self.root_v1,
            "catalog-v1.sig": b"\x01" * 64,
            "catalog-v2.json": b'{"catalogSequence":1}',
            "catalog-v2.sig": b'{"algorithm":"ml-dsa-87"}',
            "active-pair.json": json.dumps({"payload": {"pairID": "a" * 64}}).encode(),
            f"catalog-history/{'a' * 64}/catalog-v2.json": b'{"catalogSequence":1}',
        }
        for key, data in objects.items():
            (self.remote / key).parent.mkdir(parents=True, exist_ok=True)
            (self.remote / key).write_bytes(data)
        self.environment = dict(
            os.environ,
            PATH=f"{tools}{os.pathsep}{os.environ['PATH']}",
            FAKE_REMOTE=str(self.remote),
            FAKE_CATALOG_ROOT=CATALOG_ROOT,
            FAKE_R2_LOG=str(self.log),
            R2_REQUEST=str(self.fake_r2),
            DEACTIVATE_ATTEMPTS="2",
            DEACTIVATE_PAUSE_SECONDS="0",
        )

    def tearDown(self) -> None:
        self.directory.cleanup()

    def deactivate(self, expected_root_v1: str | None = None, **extra: str) -> subprocess.CompletedProcess[str]:
        expected = expected_root_v1 or hashlib.sha256(self.root_v1).hexdigest()
        return subprocess.run(
            ["bash", str(SCRIPT), CATALOG_ROOT, "models-bucket", expected],
            env={**self.environment, **extra},
            capture_output=True,
            text=True,
            check=False,
        )

    def remaining(self) -> set[str]:
        return {str(path.relative_to(self.remote)) for path in self.remote.rglob("*") if path.is_file()}

    def test_only_the_pointer_is_removed_and_the_root_catalog_is_checked(self) -> None:
        result = self.deactivate()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text(encoding="utf-8"), "DELETE models-bucket active-pair.json\n")
        self.assertEqual(
            self.remaining(),
            {
                "catalog-v1.json",
                "catalog-v1.sig",
                "catalog-v2.json",
                "catalog-v2.sig",
                f"catalog-history/{'a' * 64}/catalog-v2.json",
            },
        )
        # A second run finds no pointer, removes nothing, and checks the root catalog again.
        again = self.deactivate()
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual(self.log.read_text(encoding="utf-8").count("DELETE"), 1)

    def test_a_changed_root_catalog_or_a_pointer_that_stays_fails(self) -> None:
        changed = self.deactivate(expected_root_v1="0" * 64)
        self.assertNotEqual(changed.returncode, 0)
        self.assertIn("Root catalog-v1.json has SHA-256", changed.stderr)
        # The root catalog is checked before the delete, so a changed root catalog removes nothing.
        log = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        self.assertNotIn("DELETE", log)
        self.assertIn("active-pair.json", self.remaining())

        (self.remote / "active-pair.json").write_bytes(b"{}")
        stays = self.deactivate(FAKE_R2_KEEPS_OBJECTS="1")
        self.assertNotEqual(stays.returncode, 0)
        self.assertIn("still answers", stays.stderr)


if __name__ == "__main__":
    unittest.main()
