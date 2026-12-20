from __future__ import annotations

import hashlib
import importlib.util
import json
import base64
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import quote


SCRIPT = Path(__file__).resolve().parents[1] / "verify-ml-release-pair.py"
SPEC = importlib.util.spec_from_file_location("verify_ml_release_pair", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class VerifyMLReleasePairTests(unittest.TestCase):
    def make_pair(self) -> tuple[tempfile.TemporaryDirectory[str], Path, dict]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        catalogs = {
            "catalog-v1.json": {"schemaVersion": 1, "models": []},
            "catalog-v2.json": {
                "schemaVersion": 2,
                "catalogSequence": 4,
                "models": [
                    {
                        "id": "model-one",
                        "revision": "revision-1",
                        "releaseSequence": 3,
                    }
                ],
            },
        }
        for name, value in catalogs.items():
            (root / name).write_text(json.dumps(value), encoding="utf-8")
        (root / "catalog-v1.sig").write_bytes(b"a" * 64)
        (root / "catalog-v2.sig").write_bytes(b"b" * 64)

        files = []
        for name in sorted(MODULE.EXPECTED_FILES):
            data = (root / name).read_bytes()
            files.append(
                {
                    "path": name,
                    "sha256": hashlib.sha256(data).hexdigest(),
                    "bytes": len(data),
                }
            )
        manifest = {
            "schemaVersion": 1,
            "catalogSequence": 4,
            "files": files,
            "models": [{"id": "model-one", "revision": "revision-1"}],
        }
        (root / "release-pair.json").write_text(json.dumps(manifest), encoding="utf-8")
        return temporary, root, manifest

    def write_pointer(self, root: Path, pair_id: str, sequence: int = 4) -> None:
        objects = []
        for name in sorted(MODULE.POINTER_OBJECT_NAMES):
            path = root / name
            objects.append(
                {
                    "name": name,
                    "path": f"catalog-history/{pair_id}/{name}",
                    "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                    "bytes": path.stat().st_size,
                }
            )
        pointer = {
            "payload": {
                "schemaVersion": 1,
                "pairID": pair_id,
                "catalogSequence": sequence,
                "objects": objects,
            },
            "signature": base64.b64encode(b"p" * 64).decode("ascii"),
        }
        (root / "active-pair.json").write_text(json.dumps(pointer), encoding="utf-8")

    def refresh_manifest_files(self, root: Path, manifest: dict) -> None:
        manifest["files"] = []
        for name in sorted(MODULE.EXPECTED_FILES):
            data = (root / name).read_bytes()
            manifest["files"].append(
                {
                    "path": name,
                    "sha256": hashlib.sha256(data).hexdigest(),
                    "bytes": len(data),
                }
            )
        (root / "release-pair.json").write_text(json.dumps(manifest), encoding="utf-8")

    def test_accepts_a_complete_pair(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        expected = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()

        pair_id, sequence = MODULE.verify_pair(root, expected)

        self.assertEqual(pair_id, expected)
        self.assertEqual(sequence, 4)

    def test_rejects_duplicate_file_entries(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        manifest["files"].append(manifest["files"][0])
        (root / "release-pair.json").write_text(json.dumps(manifest), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "file set"):
            MODULE.verify_pair(root)

    def test_rejects_boolean_file_sizes(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        manifest["files"][0]["bytes"] = True
        (root / "release-pair.json").write_text(json.dumps(manifest), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "digest entry"):
            MODULE.verify_pair(root)

    def test_rejects_missing_model_release_sequence(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        del catalog["models"][0]["releaseSequence"]
        (root / "catalog-v2.json").write_text(json.dumps(catalog), encoding="utf-8")

        with self.assertRaises(ValueError):
            MODULE.verify_pair(root)

    def test_rejects_legacy_model_missing_from_v2(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        v1 = json.loads((root / "catalog-v1.json").read_text(encoding="utf-8"))
        v1["models"] = [
            {
                "id": "legacy-model",
                "revision": "revision-legacy",
                "artifacts": [
                    {
                        "path": "Model.mlmodelc/weights.bin",
                        "url": "https://models.example.test/models/legacy/weights.bin",
                        "sha256": "a" * 64,
                        "bytes": 1,
                    }
                ],
            }
        ]
        (root / "catalog-v1.json").write_text(json.dumps(v1), encoding="utf-8")
        self.refresh_manifest_files(root, manifest)

        with self.assertRaisesRegex(ValueError, "missing from catalog-v2"):
            MODULE.verify_pair(root)

    def test_rejects_legacy_model_artifact_divergence(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        legacy_artifact = {
            "path": "Model.mlmodelc/weights.bin",
            "url": "https://models.example.test/models/legacy/weights.bin",
            "sha256": "a" * 64,
            "bytes": 1,
        }
        v1 = {"schemaVersion": 1, "models": [{
            "id": "model-one",
            "revision": "revision-1",
            "artifacts": [legacy_artifact],
        }]}
        (root / "catalog-v1.json").write_text(json.dumps(v1), encoding="utf-8")
        v2 = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        v2["models"][0]["artifacts"] = [dict(legacy_artifact, sha256="b" * 64)]
        (root / "catalog-v2.json").write_text(json.dumps(v2), encoding="utf-8")
        self.refresh_manifest_files(root, manifest)

        with self.assertRaisesRegex(ValueError, "diverges from catalog-v2"):
            MODULE.verify_pair(root)

    def test_artifact_list_emits_verified_r2_rows(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = {
            "schemaVersion": 2,
            "models": [{
                "id": "model-one",
                "revision": "revision-1",
                "artifacts": [{
                    "path": "Model.mlmodelc/weights.bin",
                    "url": "https://models.oncloud.at/models/model-one/revision-1/Model.mlmodelc/weights.bin",
                    "sha256": "a" * 64,
                    "bytes": 7,
                }],
            }],
        }
        catalog_path = root / "artifact-catalog.json"
        catalog_path.write_text(json.dumps(catalog), encoding="utf-8")

        self.assertEqual(
            MODULE.verify_artifact_list(catalog_path, "https://models.oncloud.at/models/"),
            ["models/model-one/revision-1/Model.mlmodelc/weights.bin\t" + "a" * 64 + "\t7"],
        )

    def test_artifact_list_rejects_untrusted_url(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = {
            "schemaVersion": 2,
            "models": [{
                "id": "model-one",
                "revision": "revision-1",
                "artifacts": [{
                    "path": "Model.mlmodelc/weights.bin",
                    "url": "https://example.test/models/model-one/revision-1/Model.mlmodelc/weights.bin",
                    "sha256": "a" * 64,
                    "bytes": 7,
                }],
            }],
        }
        catalog_path = root / "artifact-catalog.json"
        catalog_path.write_text(json.dumps(catalog), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "untrusted artifact URL"):
            MODULE.verify_artifact_list(catalog_path, "https://models.oncloud.at/models/")

    def test_artifact_list_matches_swift_model_id_and_revision_constraints(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)

        def write_catalog(model_id: str, revision: str) -> Path:
            catalog_path = root / "artifact-catalog.json"
            artifact_path = "Model.mlmodelc/weights.bin"
            catalog_path.write_text(
                json.dumps(
                    {
                        "schemaVersion": 2,
                        "models": [{
                            "id": model_id,
                            "revision": revision,
                            "artifacts": [{
                                "path": artifact_path,
                                "url": f"https://models.oncloud.at/models/{model_id}/{revision}/{artifact_path}",
                                "sha256": "a" * 64,
                                "bytes": 7,
                            }],
                        }],
                    }
                ),
                encoding="utf-8",
            )
            return catalog_path

        self.assertEqual(
            MODULE.verify_artifact_list(write_catalog("x", "r1"), "https://models.oncloud.at/models/"),
            ["models/x/r1/Model.mlmodelc/weights.bin\t" + "a" * 64 + "\t7"],
        )
        for model_id in ("Model", "model.one", "model--one", "a" * 129):
            with self.subTest(model_id=model_id):
                with self.assertRaisesRegex(ValueError, "model metadata"):
                    MODULE.verify_artifact_list(write_catalog(model_id, "r1"), "https://models.oncloud.at/models/")
        for revision in ("revision.", "r" * 129):
            with self.subTest(revision=revision):
                with self.assertRaisesRegex(ValueError, "model metadata"):
                    MODULE.verify_artifact_list(write_catalog("x", revision), "https://models.oncloud.at/models/")

    def test_artifact_list_omits_retired_rows(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = {
            "schemaVersion": 2,
            "models": [
                {"id": "retired", "revision": "old", "availability": "retired"},
                {
                    "id": "model-one",
                    "revision": "revision-1",
                    "artifacts": [{
                        "path": "Model.mlmodelc/weights.bin",
                        "url": "https://models.oncloud.at/models/model-one/revision-1/Model.mlmodelc/weights.bin",
                        "sha256": "a" * 64,
                        "bytes": 7,
                    }],
                },
            ],
        }
        catalog_path = root / "artifact-catalog.json"
        catalog_path.write_text(json.dumps(catalog), encoding="utf-8")

        self.assertEqual(
            MODULE.verify_artifact_list(catalog_path, "https://models.oncloud.at/models/"),
            ["models/model-one/revision-1/Model.mlmodelc/weights.bin\t" + "a" * 64 + "\t7"],
        )

    def test_pair_accepts_a_retired_tombstone(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        catalog["models"][0]["availability"] = "retired"
        (root / "catalog-v2.json").write_text(json.dumps(catalog), encoding="utf-8")
        manifest["models"] = [{
            "id": "model-one",
            "revision": "revision-1",
            "availability": "retired",
        }]
        self.refresh_manifest_files(root, manifest)

        MODULE.verify_pair(root)

    def test_pair_rejects_a_legacy_mapping_to_a_retired_model(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        v1 = {
            "schemaVersion": 1,
            "models": [{
                "id": "model-one",
                "revision": "revision-1",
                "artifacts": [{"path": "Model.mlmodelc/weights.bin"}],
            }],
        }
        (root / "catalog-v1.json").write_text(json.dumps(v1), encoding="utf-8")
        v2 = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        v2["models"][0]["availability"] = "retired"
        (root / "catalog-v2.json").write_text(json.dumps(v2), encoding="utf-8")
        manifest["models"] = [{
            "id": "model-one",
            "revision": "revision-1",
            "availability": "retired",
        }]
        self.refresh_manifest_files(root, manifest)

        with self.assertRaisesRegex(ValueError, "must map to an active V2 model"):
            MODULE.verify_pair(root)

    def test_pair_and_artifact_list_accept_a_catalog_with_and_without_ml_features(self) -> None:
        for ml_features in (None, {"smartSearch": {"state": "paused", "notice": {"en": "Paused"}}}):
            with self.subTest(ml_features=ml_features):
                temporary, root, manifest = self.make_pair()
                self.addCleanup(temporary.cleanup)
                catalog = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
                catalog["models"][0]["artifacts"] = [{
                    "path": "Model.mlmodelc/weights.bin",
                    "url": "https://models.oncloud.at/models/model-one/revision-1/Model.mlmodelc/weights.bin",
                    "sha256": "a" * 64,
                    "bytes": 7,
                }]
                legacy = json.loads((root / "catalog-v1.json").read_text(encoding="utf-8"))
                if ml_features is not None:
                    catalog["mlFeatures"] = ml_features
                    legacy["mlFeatures"] = ml_features
                (root / "catalog-v2.json").write_text(json.dumps(catalog), encoding="utf-8")
                (root / "catalog-v1.json").write_text(json.dumps(legacy), encoding="utf-8")
                self.refresh_manifest_files(root, manifest)

                self.assertEqual(MODULE.verify_pair(root)[1], 4)
                self.assertEqual(
                    len(MODULE.verify_artifact_list(root / "catalog-v2.json", "https://models.oncloud.at/models/")),
                    1,
                )

    def test_pair_rejects_unknown_availability(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        catalog = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        catalog["models"][0]["availability"] = "paused"
        (root / "catalog-v2.json").write_text(json.dumps(catalog), encoding="utf-8")
        self.refresh_manifest_files(root, manifest)

        with self.assertRaisesRegex(ValueError, "catalog model metadata"):
            MODULE.verify_pair(root)

    def test_accepts_a_valid_active_pointer(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)

        self.assertEqual(MODULE.verify_pointer(root / "active-pair.json", pair_id), (pair_id, 4))
        self.assertEqual(MODULE.verify_pair(root, pair_id), (pair_id, 4))

    def test_rejects_active_pointer_path_escape(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)
        pointer = json.loads((root / "active-pair.json").read_text(encoding="utf-8"))
        pointer["payload"]["objects"][0]["path"] = f"catalog-history/{pair_id}/../catalog-v1.json"
        (root / "active-pair.json").write_text(json.dumps(pointer), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "pointer object"):
            MODULE.verify_pointer(root / "active-pair.json", pair_id)

    def test_rejects_active_pointer_hash_mismatch(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)
        pointer = json.loads((root / "active-pair.json").read_text(encoding="utf-8"))
        pointer["payload"]["objects"][0]["sha256"] = "0" * 64
        (root / "active-pair.json").write_text(json.dumps(pointer), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "active pointer file mismatch"):
            MODULE.verify_pair(root, pair_id)

    def test_rejects_stale_active_pointer_sequence(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id, sequence=3)

        with self.assertRaisesRegex(ValueError, "active pointer does not match"):
            MODULE.verify_pair(root, pair_id)

    def test_rejects_invalid_active_pointer_signature_encoding(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)
        pointer = json.loads((root / "active-pair.json").read_text(encoding="utf-8"))
        pointer["signature"] = "not-base64"
        (root / "active-pair.json").write_text(json.dumps(pointer), encoding="utf-8")

        with self.assertRaisesRegex(ValueError, "pointer signature"):
            MODULE.verify_pointer(root / "active-pair.json", pair_id)

    def test_pointer_signature_length_follows_its_algorithm(self) -> None:
        temporary, root, _ = self.make_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)
        pointer = json.loads((root / "active-pair.json").read_text(encoding="utf-8"))
        pointer["algorithm"] = "ml-dsa-87"
        for signature_bytes, algorithm, accepted in (
            (4627, "ml-dsa-87", True),
            (64, "ml-dsa-87", False),
            (4627, "unknown", False),
        ):
            pointer["algorithm"] = algorithm
            pointer["signature"] = base64.b64encode(b"p" * signature_bytes).decode("ascii")
            (root / "active-pair.json").write_text(json.dumps(pointer), encoding="utf-8")
            if accepted:
                self.assertEqual(MODULE.verify_pointer(root / "active-pair.json", pair_id), (pair_id, 4))
            else:
                with self.assertRaisesRegex(ValueError, "pointer signature"):
                    MODULE.verify_pointer(root / "active-pair.json", pair_id)


BASE = "https://models.oncloud.at/models/"


def artifact(model_id: str, revision: str, path: str, digest: str = "a" * 64, size: int = 7) -> dict:
    return {"path": path, "url": f"{BASE}{model_id}/{revision}/{quote(path)}", "sha256": digest, "bytes": size}


class ModularCatalogTests(unittest.TestCase):
    """The modular catalog is a second document of the same release; the current pair stays as it is."""

    make_pair = VerifyMLReleasePairTests.make_pair
    write_pointer = VerifyMLReleasePairTests.write_pointer
    refresh_manifest_files = VerifyMLReleasePairTests.refresh_manifest_files

    def make_modular_pair(
        self, full_path: str = "Model.mlmodelc/weights.bin"
    ) -> tuple[tempfile.TemporaryDirectory[str], Path, dict]:
        temporary, root, manifest = self.make_pair()
        full = [artifact("model-one", "revision-1", full_path)]
        v2 = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
        v2["models"][0]["artifacts"] = full
        v2["models"][0]["capabilities"] = ["imageEmbedding", "textEmbedding"]
        (root / "catalog-v2.json").write_text(json.dumps(v2), encoding="utf-8")
        v1 = {"schemaVersion": 1, "models": [{"id": "model-one", "revision": "revision-1", "artifacts": full}]}
        (root / "catalog-v1.json").write_text(json.dumps(v1), encoding="utf-8")
        self.refresh_manifest_files(root, manifest)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        model = dict(v2["models"][0])
        del model["artifacts"]
        model["parts"] = [
            {"role": "full", "revision": "revision-1", "artifacts": full},
            {"role": "text", "revision": "t1-aaaa", "artifacts": [artifact("model-one", "t1-aaaa", "Text.mlmodelc/weights.bin")]},
            {"role": "image", "revision": "i1-bbbb", "artifacts": [artifact("model-one", "i1-bbbb", "Image.mlmodelc/weights.bin")]},
        ]
        self.write_modular(root, pair_id, {"schemaVersion": 3, "catalogSequence": 4, "models": [model]})
        return temporary, root, manifest

    def write_modular(self, root: Path, pair_id: str, catalog: dict, sequence: int = 4) -> None:
        (root / "catalog-v3.json").write_text(json.dumps(catalog), encoding="utf-8")
        (root / "catalog-v3.sig").write_bytes(b"c" * 64)
        objects = [
            {
                "name": name,
                "path": f"catalog-history/{pair_id}/{name}",
                "sha256": hashlib.sha256((root / name).read_bytes()).hexdigest(),
                "bytes": (root / name).stat().st_size,
            }
            for name in sorted(MODULE.MODULAR_OBJECT_NAMES)
        ]
        pointer = {
            "payload": {"schemaVersion": 3, "pairID": pair_id, "catalogSequence": sequence, "objects": objects},
            "signature": base64.b64encode(b"p" * 64).decode("ascii"),
        }
        (root / "active-v3.json").write_text(json.dumps(pointer), encoding="utf-8")

    def modular(self, root: Path) -> dict:
        return json.loads((root / "catalog-v3.json").read_text(encoding="utf-8"))

    @staticmethod
    def signed_payload(*arguments, keys) -> str:
        if arguments[0] == "--pointer-payload":
            pointer = json.loads(arguments[1].read_text(encoding="utf-8"))
            return json.dumps(pointer["payload"])
        return "Catalog signature is valid"

    def test_rejects_a_dummy_modular_catalog_signature(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)

        with self.assertRaisesRegex(ValueError, "Catalog signature is invalid"):
            MODULE.verify_pair(root)

    def test_rejects_a_dummy_downloaded_modular_pointer_signature(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)

        result = subprocess.run(
            [sys.executable, "-B", str(SCRIPT), "--modular-pointer", str(root / "active-v3.json")],
            capture_output=True, text=True,
        )

        self.assertEqual(result.returncode, 1)
        self.assertIn("Active pointer signature is invalid", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(len(result.stderr.splitlines()), 1)

    def test_cli_reports_validation_and_io_errors_without_tracebacks(self) -> None:
        temporary, root, manifest = self.make_pair()
        self.addCleanup(temporary.cleanup)
        manifest_path = root / "release-pair.json"
        self.write_pointer(root, hashlib.sha256(manifest_path.read_bytes()).hexdigest())
        pointer_path = (root / "active-pair.json").rename(root / "bad-pointer.json")
        pointer = json.loads(pointer_path.read_text(encoding="utf-8"))
        pointer["algorithm"] = []
        pointer_path.write_text(json.dumps(pointer), encoding="utf-8")
        cases = {
            "missing V3 files": ([str(root), "--require-modular"], 1, "modular catalog file set is incomplete"),
            "missing pointer": (["--pointer", str(root / "missing.json")], 1, "No such file or directory"),
            "pointer algorithm type": (["--pointer", str(pointer_path)], 1, "pointer signature algorithm is invalid"),
            "missing mode": ([], 2, "directory is required"),
        }
        for name, (arguments, code, cause) in cases.items():
            with self.subTest(name):
                result = subprocess.run([sys.executable, "-B", str(SCRIPT), *arguments], capture_output=True, text=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertIn(cause, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                if code == 1:
                    self.assertEqual(len(result.stderr.splitlines()), 1)

        invalid_path = dict(manifest["files"][0], path=[])
        invalid_files = [invalid_path, *manifest["files"][1:]]
        for document, cause in (
            ([], "release pair must be an object"),
            (dict(manifest, files=invalid_files), "release pair file set is invalid"),
            (dict(manifest, extra={"value": float("nan")}), "non-standard JSON constant: NaN"),
            (dict(manifest, extra={"value": float("inf")}), "non-standard JSON constant: Infinity"),
            (dict(manifest, extra={"value": float("-inf")}), "non-standard JSON constant: -Infinity"),
        ):
            with self.subTest(cause):
                manifest_path.write_text(json.dumps(document), encoding="utf-8")
                result = subprocess.run([sys.executable, "-B", str(SCRIPT), str(root)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(result.stderr.splitlines(), [cause])

    def test_accepts_percent_encoded_full_artifact_name(self) -> None:
        temporary, root, _ = self.make_modular_pair("Model.mlmodelc/weights file.bin")
        self.addCleanup(temporary.cleanup)

        for explicit_base in (None, BASE):
            with self.subTest(explicit_base=explicit_base):
                with patch.object(MODULE, "verify_pinned_signature", side_effect=self.signed_payload):
                    self.assertEqual(MODULE.verify_pair(root, artifact_base_url=explicit_base)[1], 4)

    def test_modular_pointer_requires_unique_fields_and_the_signed_payload(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)
        pointer = root / "active-v3.json"
        source = pointer.read_text(encoding="utf-8")
        duplicate = source.replace('"schemaVersion": 3', '"schemaVersion": 3, "schemaVersion": 3', 1)
        payload = json.loads(source)["payload"]
        other_payload = dict(payload, catalogSequence=5)

        for mode, arguments in {"directory": [str(root)], "pointer": ["--modular-pointer", str(pointer)]}.items():
            with self.subTest(mode=mode), patch.object(sys, "argv", [str(SCRIPT), *arguments]):
                pointer.write_text(duplicate, encoding="utf-8")
                with patch.object(MODULE, "verify_pinned_signature", side_effect=self.signed_payload) as verifier:
                    with self.assertRaisesRegex(ValueError, "duplicate JSON key: schemaVersion"):
                        MODULE.main()
                    verifier.assert_not_called()

                pointer.write_text(source, encoding="utf-8")
                with patch.object(MODULE, "verify_pinned_signature", return_value=json.dumps(other_payload)):
                    with self.assertRaisesRegex(ValueError, "payload differs from the signed payload"):
                        MODULE.main()

    def test_modular_artifact_urls_must_match_the_requested_base(self) -> None:
        cases = {
            "different scheme": (BASE.replace("https:", "http:"), "", BASE),
            "different host": ("https://assets.example.test/models/", "", BASE),
            "different port": ("https://models.oncloud.at:8443/models/", "", BASE),
            "different prefix": ("https://models.oncloud.at/other/", "", BASE),
            "encoded dot segment": (BASE + "%2e%2e/", "", BASE),
            "encoded slash": (BASE + "nested%2Fname/", "", BASE),
            "encoded backslash": (BASE + "nested%5Cname/", "", BASE),
            "userinfo": ("https://user@models.oncloud.at/models/", "", BASE),
            "empty userinfo": ("https://@models.oncloud.at/models/", "", BASE),
            "empty query": (BASE, "?", BASE),
            "empty fragment": (BASE, "#", BASE),
            "encoded dot in base": (BASE + "%2e/", "", BASE + "%2e/"),
            "encoded slash in base": (BASE + "%2f/", "", BASE + "%2f/"),
            "encoded backslash in base": (BASE + "%5c/", "", BASE + "%5c/"),
            "empty userinfo in base": (BASE, "", "https://@models.oncloud.at/models/"),
            "empty query in base": (BASE, "", BASE + "?"),
            "empty fragment in base": (BASE, "", BASE + "#"),
        }
        for name, (prefix, terminator, expected_base) in cases.items():
            with self.subTest(name):
                temporary, root, manifest = self.make_modular_pair()
                self.addCleanup(temporary.cleanup)
                for catalog_name in ("catalog-v1.json", "catalog-v2.json", "catalog-v3.json"):
                    file = root / catalog_name
                    document = file.read_text(encoding="utf-8").replace(BASE, prefix)
                    suffix = '/model-one/revision-1/Model.mlmodelc/weights.bin'
                    document = document.replace(suffix + '"', suffix + terminator + '"')
                    file.write_text(document, encoding="utf-8")
                self.refresh_manifest_files(root, manifest)
                pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
                self.write_modular(root, pair_id, self.modular(root))

                arguments = [str(SCRIPT), str(root), "--artifact-base-url", expected_base]
                message = "public HTTPS directory" if expected_base != BASE else "untrusted artifact URL"
                with patch.object(sys, "argv", arguments):
                    with patch.object(MODULE, "verify_pinned_signature", side_effect=self.signed_payload):
                        with self.assertRaisesRegex(ValueError, message):
                            MODULE.main()

    def test_rejects_a_modular_catalog_that_diverges_from_the_current_catalog(self) -> None:
        pair_id_of = lambda root: hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        # Each row names the message of the guard that must fire, so that a second guard cannot hide a removed one.
        mutations = {
            "full part diverges": (
                lambda c: c["models"][0]["parts"][0]["artifacts"][0].update(sha256="b" * 64),
                "has no full part equal to catalog-v2",
            ),
            "full part missing": (
                lambda c: c["models"][0].update(parts=c["models"][0]["parts"][1:]),
                "has no full part equal to catalog-v2",
            ),
            "model revision differs": (
                lambda c: c["models"][0].update(revision="revision-2"),
                "diverges from catalog-v2 in revision",
            ),
            "model missing": (lambda c: c.update(models=[]), "models do not match catalog-v2"),
            "sequence differs": (lambda c: c.update(catalogSequence=5), "does not match the release pair"),
            "features differ": (
                lambda c: c.update(mlFeatures={"smartSearch": {"state": "paused"}}),
                "features diverge from catalog-v2",
            ),
            "schema differs": (lambda c: c.update(schemaVersion=2), "does not match the release pair"),
            "field differs": (
                lambda c: c["models"][0].update(sourceRevision="c" * 40),
                "diverges from catalog-v2 in sourceRevision",
            ),
            "duplicate role": (
                lambda c: c["models"][0]["parts"].append(
                    {
                        "role": "text",
                        "revision": "t2-cccc",
                        "artifacts": [artifact("model-one", "t2-cccc", "Text.mlmodelc/weights.bin")],
                    }
                ),
                "modular catalog part is invalid",
            ),
            "unknown role": (
                lambda c: c["models"][0]["parts"][1].update(role="futurePart"),
                "modular catalog part is invalid",
            ),
            "duplicate part revision": (
                lambda c: c["models"][0]["parts"][2].update(revision="t1-aaaa"),
                "part revisions repeat",
            ),
            "full part of another revision": (
                lambda c: c["models"][0]["parts"][0].update(revision="revision-2"),
                "untrusted artifact URL",
            ),
            "part url of another revision": (
                lambda c: c["models"][0]["parts"][1]["artifacts"][0].update(
                    url=f"{BASE}model-one/revision-1/Text.mlmodelc/weights.bin"
                ),
                "untrusted artifact URL",
            ),
            "foreign part url": (
                lambda c: c["models"][0]["parts"][1]["artifacts"][0].update(
                    url="https://example.test/models/model-one/t1-aaaa/Text.mlmodelc/weights.bin"
                ),
                "untrusted artifact URL",
            ),
        }
        for name, (mutate, message) in mutations.items():
            with self.subTest(name):
                temporary, root, _ = self.make_modular_pair()
                self.addCleanup(temporary.cleanup)
                catalog = self.modular(root)
                mutate(catalog)
                self.write_modular(root, pair_id_of(root), catalog)

                with self.assertRaisesRegex(ValueError, message):
                    MODULE.verify_pair(root)

    def test_rejects_a_modular_pointer_of_another_pair_or_another_schema(self) -> None:
        for name, (change, message) in {
            "other pair": (lambda p: p["payload"].update(pairID="f" * 64), "pair hash mismatch|pointer object"),
            "other sequence": (lambda p: p["payload"].update(catalogSequence=3), "modular pointer does not match"),
            "current pointer schema": (lambda p: p["payload"].update(schemaVersion=1), "pointer schema"),
            "other pair with its own paths": (
                lambda p: (
                    p["payload"].update(pairID="f" * 64),
                    [o.update(path=f"catalog-history/{'f' * 64}/{o['name']}") for o in p["payload"]["objects"]],
                ),
                "pair hash mismatch",
            ),
            "foreign object": (
                lambda p: p["payload"]["objects"][0].update(
                    name="catalog-v2.json", path=f"catalog-history/{p['payload']['pairID']}/catalog-v2.json"
                ),
                "pointer object",
            ),
            "changed catalog": (
                lambda p: p["payload"]["objects"][0].update(sha256="0" * 64),
                "modular pointer file mismatch",
            ),
        }.items():
            with self.subTest(name):
                temporary, root, _ = self.make_modular_pair()
                self.addCleanup(temporary.cleanup)
                pointer = json.loads((root / "active-v3.json").read_text(encoding="utf-8"))
                change(pointer)
                (root / "active-v3.json").write_text(json.dumps(pointer), encoding="utf-8")

                with self.assertRaisesRegex(ValueError, message):
                    MODULE.verify_pair(root)

    def test_a_part_needs_a_capability_that_the_model_has(self) -> None:
        for role, remaining in (("text", ["imageEmbedding"]), ("image", ["textEmbedding"])):
            with self.subTest(role):
                temporary, root, manifest = self.make_modular_pair()
                self.addCleanup(temporary.cleanup)
                v2 = json.loads((root / "catalog-v2.json").read_text(encoding="utf-8"))
                v2["models"][0]["capabilities"] = remaining
                (root / "catalog-v2.json").write_text(json.dumps(v2), encoding="utf-8")
                self.refresh_manifest_files(root, manifest)
                pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
                catalog = self.modular(root)
                catalog["models"][0]["capabilities"] = remaining
                self.write_modular(root, pair_id, catalog)

                with self.assertRaisesRegex(ValueError, f"modular {role} part needs a capability"):
                    MODULE.verify_pair(root)

    def test_the_modular_files_come_as_a_set(self) -> None:
        for missing in ("catalog-v3.json", "catalog-v3.sig", "active-v3.json"):
            with self.subTest(missing):
                temporary, root, _ = self.make_modular_pair()
                self.addCleanup(temporary.cleanup)
                (root / missing).unlink()

                with self.assertRaisesRegex(ValueError, "file set is incomplete"):
                    MODULE.verify_pair(root)

    def test_a_modular_pointer_names_exactly_the_modular_objects(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.assertEqual(
            MODULE.verify_pointer(root / "active-v3.json", pair_id, 3, MODULE.MODULAR_OBJECT_NAMES), (pair_id, 4)
        )
        for name, change in {
            "current object": lambda objects: objects[0].update(
                name="catalog-v2.json", path=f"catalog-history/{pair_id}/catalog-v2.json"
            ),
            "missing object": lambda objects: objects.pop(),
            "repeated object": lambda objects: objects[1].update(
                name=objects[0]["name"], path=objects[0]["path"]
            ),
        }.items():
            with self.subTest(name):
                pointer = json.loads((root / "active-v3.json").read_text(encoding="utf-8"))
                change(pointer["payload"]["objects"])
                (root / "other.json").write_text(json.dumps(pointer), encoding="utf-8")

                with self.assertRaisesRegex(ValueError, "pointer object"):
                    MODULE.verify_pointer(root / "other.json", pair_id, 3, MODULE.MODULAR_OBJECT_NAMES)

    def test_the_current_pointer_never_lists_a_modular_object(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)
        pair_id = hashlib.sha256((root / "release-pair.json").read_bytes()).hexdigest()
        self.write_pointer(root, pair_id)

        with patch.object(MODULE, "verify_pinned_signature", side_effect=self.signed_payload):
            self.assertEqual(MODULE.verify_pair(root, pair_id), (pair_id, 4))
        names = {item["name"] for item in json.loads((root / "active-pair.json").read_text())["payload"]["objects"]}
        self.assertEqual(names, MODULE.POINTER_OBJECT_NAMES)
        self.assertFalse(names & MODULE.MODULAR_OBJECT_NAMES)

    def test_artifact_list_covers_every_part_of_the_modular_catalog(self) -> None:
        temporary, root, _ = self.make_modular_pair()
        self.addCleanup(temporary.cleanup)

        rows = MODULE.verify_artifact_list(root / "catalog-v3.json", BASE)

        self.assertEqual(
            sorted(row.split("\t")[0] for row in rows),
            [
                "models/model-one/i1-bbbb/Image.mlmodelc/weights.bin",
                "models/model-one/revision-1/Model.mlmodelc/weights.bin",
                "models/model-one/t1-aaaa/Text.mlmodelc/weights.bin",
            ],
        )


if __name__ == "__main__":
    unittest.main()
