#!/usr/bin/env python3

from __future__ import annotations

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
from urllib.parse import SplitResult, unquote, urlsplit

EXPECTED_FILES = {
    "catalog-v1.json",
    "catalog-v1.sig",
    "catalog-v2.json",
    "catalog-v2.sig",
}
POINTER_OBJECT_NAMES = EXPECTED_FILES | {"release-pair.json"}
MODULAR_OBJECT_NAMES = {"catalog-v3.json", "catalog-v3.sig"}
MODULAR_POINTER_SCHEMA = 3
# Fields that the modular catalog repeats from the current catalog; the two must agree.
COMMON_MODEL_FIELDS = (
    "id", "availability", "compatibilityKey", "releaseSequence", "revision", "descriptor", "sourceRevision",
    "licenseIdentifier", "role", "capabilities", "qualification",
)
SHA256 = re.compile(r"^[0-9a-f]{64}$")
SIGNATURE_BYTES = {"ed25519": 64, "ml-dsa-87": 4627}
MODEL_ID = re.compile(r"^(?:[a-z0-9]|[a-z0-9](?:[a-z0-9]|-(?!-)){0,126}[a-z0-9])$")
MODEL_REVISION = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
MAX_ARTIFACT_BYTES = 1_073_741_824
DEFAULT_ARTIFACT_BASE_URL = "https://models.oncloud.at/models/"


def unique_json_object(pairs: list[tuple[str, object]]) -> dict:
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def reject_json_constant(value: str) -> None:
    raise ValueError(f"non-standard JSON constant: {value}")


def read_json(path: Path):
    return json.loads(
        path.read_text(encoding="utf-8"), object_pairs_hook=unique_json_object, parse_constant=reject_json_constant
    )


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(4 * 1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


PART_ROLES = {"full", "image", "text"}


def decoded_path_parts(path: str) -> list[str]:
    return [unquote(part, errors="strict") for part in path.split("/")]


def verify_base_url(base_url: str) -> SplitResult:
    parsed_base = urlsplit(base_url)
    if (
        parsed_base.scheme != "https"
        or not parsed_base.hostname
        or parsed_base.username is not None
        or "?" in base_url
        or "#" in base_url
        or not parsed_base.path.endswith("/")
        or any(part in {".", ".."} or "/" in part or "\\" in part for part in decoded_path_parts(parsed_base.path))
    ):
        raise ValueError("artifact base URL must be a public HTTPS directory")
    return parsed_base


def verify_artifacts(model_id: str, revision: str, artifacts: object, parsed_base: SplitResult, seen: set[str]) -> list[str]:
    """Rows of one immutable artifact set that lives at <base>/<model id>/<revision>/<path>."""
    if not isinstance(artifacts, list) or not artifacts:
        raise ValueError("artifact catalog model metadata is invalid")
    base_parts = decoded_path_parts(parsed_base.path.rstrip("/"))
    rows: list[str] = []
    for artifact in artifacts:
        if not isinstance(artifact, dict):
            raise ValueError("artifact catalog entry is invalid")
        path = artifact.get("path")
        digest = artifact.get("sha256")
        byte_count = artifact.get("bytes")
        url = artifact.get("url")
        if (
            not isinstance(path, str)
            or path.startswith("/")
            or "\\" in path
            or any(part in {"", ".", ".."} for part in path.split("/"))
            or not isinstance(digest, str)
            or SHA256.fullmatch(digest) is None
            or not isinstance(byte_count, int)
            or isinstance(byte_count, bool)
            or not 0 < byte_count <= MAX_ARTIFACT_BYTES
            or not isinstance(url, str)
        ):
            raise ValueError("artifact catalog contains invalid artifact metadata")
        artifact_url = urlsplit(url)
        expected_parts = base_parts + [model_id, revision] + path.split("/")
        if (
            artifact_url.scheme != parsed_base.scheme
            or artifact_url.hostname != parsed_base.hostname
            or artifact_url.port != parsed_base.port
            or artifact_url.username is not None
            or "?" in url
            or "#" in url
            or decoded_path_parts(artifact_url.path) != expected_parts
        ):
            raise ValueError("artifact catalog contains an untrusted artifact URL")
        key = "/".join(expected_parts).removeprefix("/")
        if key in seen:
            raise ValueError("artifact catalog contains a duplicate artifact")
        seen.add(key)
        rows.append(f"{key}\t{digest}\t{byte_count}")
    return rows


def verify_model_identity(model: object) -> tuple[str, str, str]:
    if not isinstance(model, dict):
        raise ValueError("artifact catalog model is invalid")
    availability = model.get("availability", "active")
    if not isinstance(availability, str) or availability not in {"active", "retired"}:
        raise ValueError("artifact catalog model availability is invalid")
    model_id = model.get("id")
    revision = model.get("revision")
    if (
        not isinstance(model_id, str)
        or MODEL_ID.fullmatch(model_id) is None
        or not isinstance(revision, str)
        or MODEL_REVISION.fullmatch(revision) is None
    ):
        raise ValueError("artifact catalog model metadata is invalid")
    return model_id, revision, availability


def verify_artifact_list(catalog_path: Path, base_url: str) -> list[str]:
    """Rows of every immutable object that a current (schema 2) or modular (schema 3) catalog names."""
    catalog = read_json(catalog_path)
    if not isinstance(catalog, dict) or catalog.get("schemaVersion") not in (2, 3):
        raise ValueError("artifact catalog schema is invalid")
    parsed_base = verify_base_url(base_url)
    models = catalog.get("models")
    if not isinstance(models, list):
        raise ValueError("artifact catalog models are invalid")

    rows: list[str] = []
    seen: set[str] = set()
    for model in models:
        model_id, revision, availability = verify_model_identity(model)
        if availability == "retired":
            continue
        if catalog["schemaVersion"] == 2:
            rows += verify_artifacts(model_id, revision, model.get("artifacts"), parsed_base, seen)
            continue
        for part in verify_parts(model):
            rows += verify_artifacts(model_id, part["revision"], part["artifacts"], parsed_base, seen)
    if not rows:
        raise ValueError("artifact catalog contains no model artifacts")
    return rows


def verify_parts(model: dict) -> list[dict]:
    parts = model.get("parts")
    if not isinstance(parts, list) or not parts or any(not isinstance(part, dict) for part in parts):
        raise ValueError("modular catalog parts are invalid")
    roles: set[str] = set()
    for part in parts:
        role = part.get("role")
        revision = part.get("revision")
        if (
            not isinstance(role, str)
            or role not in PART_ROLES
            or role in roles
            or not isinstance(revision, str)
            or MODEL_REVISION.fullmatch(revision) is None
        ):
            raise ValueError("modular catalog part is invalid")
        roles.add(role)
    if len({part["revision"] for part in parts}) != len(parts):
        raise ValueError("modular catalog part revisions repeat")
    return parts


def verify_pointer(
    pointer_path: Path,
    expected_pair: str | None = None,
    schema_version: int = 1,
    object_names: set[str] = POINTER_OBJECT_NAMES,
) -> tuple[str, int]:
    payload = read_pointer_payload(pointer_path, expected_pair, schema_version, object_names)
    return payload["pairID"], payload["catalogSequence"]


def read_pointer_payload(
    pointer_path: Path, expected_pair: str | None, schema_version: int, object_names: set[str]
) -> dict:
    pointer = read_json(pointer_path)
    if not isinstance(pointer, dict) or set(pointer) not in ({"payload", "signature"}, {"payload", "signature", "algorithm"}):
        raise ValueError("active pointer fields are invalid")
    signature = pointer.get("signature")
    try:
        signature_bytes = base64.b64decode(signature, validate=True)
    except (ValueError, TypeError):
        raise ValueError("active pointer signature is invalid") from None
    # A pointer without an algorithm carries a legacy Ed25519 signature.
    algorithm = pointer.get("algorithm", "ed25519")
    if not isinstance(algorithm, str):
        raise ValueError("active pointer signature algorithm is invalid")
    if len(signature_bytes) != SIGNATURE_BYTES.get(algorithm):
        raise ValueError("active pointer signature is invalid")

    payload = pointer.get("payload")
    if not isinstance(payload, dict):
        raise ValueError("active pointer payload is invalid")
    if payload.get("schemaVersion") != schema_version:
        raise ValueError("active pointer schema is invalid")
    pair_id = payload.get("pairID")
    sequence = payload.get("catalogSequence")
    if not isinstance(pair_id, str) or SHA256.fullmatch(pair_id) is None:
        raise ValueError("active pointer pair ID is invalid")
    if not isinstance(sequence, int) or isinstance(sequence, bool) or not 0 < sequence < 2**64:
        raise ValueError("active pointer sequence is invalid")
    if expected_pair is not None and pair_id != expected_pair:
        raise ValueError("active pointer pair hash mismatch")

    objects = payload.get("objects")
    if (
        not isinstance(objects, list)
        or len(objects) != len(object_names)
        or any(not isinstance(item, dict) for item in objects)
    ):
        raise ValueError("active pointer object set is invalid")
    names: set[str] = set()
    for item in objects:
        name = item.get("name")
        path = item.get("path")
        digest = item.get("sha256")
        size = item.get("bytes")
        if (
            not isinstance(name, str)
            or name not in object_names
            or name in names
            or not isinstance(path, str)
            or path.startswith("/")
            or "\\" in path
            or any(part in {"", ".", ".."} for part in path.split("/"))
            or path != f"catalog-history/{pair_id}/{name}"
            or not isinstance(digest, str)
            or SHA256.fullmatch(digest) is None
            or not isinstance(size, int)
            or isinstance(size, bool)
            or size <= 0
        ):
            raise ValueError("active pointer object is invalid")
        names.add(name)
    if names != object_names:
        raise ValueError("active pointer object set is incomplete")
    return payload


def verify_pinned_signature(*arguments: str | Path, keys: Path | None) -> str:
    verifier = Path(__file__).resolve().with_name("verify-ml-catalog-signature.swift")
    command = ["/usr/bin/xcrun", "swift", str(verifier)]
    if keys is not None:
        command.extend(["--keys", str(keys)])
    command.extend(str(argument) for argument in arguments)
    try:
        return subprocess.run(command, check=True, capture_output=True, text=True).stdout
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{arguments[-1]}: {error.stderr.strip() or 'Signature verification failed'}") from None
    except OSError as error:
        raise ValueError(f"Cannot run the catalog signature verifier: {error}") from None


def verify_signed_pointer_payload(pointer_path: Path, payload: dict, *, keys: Path | None) -> None:
    verified = json.loads(verify_pinned_signature("--pointer-payload", pointer_path, keys=keys))
    # Compare JSON types as well as values. Python equality treats booleans and numbers as equal in some cases.
    if json.dumps(verified, sort_keys=True) != json.dumps(payload, sort_keys=True):
        raise ValueError("active pointer payload differs from the signed payload")


def infer_artifact_base(model_id: str, current: dict) -> SplitResult:
    # The current catalog names the full part. Its origin and path prefix apply to every other part.
    artifacts = current.get("artifacts")
    if not isinstance(artifacts, list) or not artifacts or not isinstance(artifacts[0], dict):
        raise ValueError("artifact catalog model metadata is invalid")
    sample = artifacts[0]
    if not isinstance(sample.get("url"), str) or not isinstance(sample.get("path"), str):
        raise ValueError("artifact catalog contains invalid artifact metadata")
    sample_url = urlsplit(sample["url"])
    url_parts = sample_url.path.split("/")
    suffix = [model_id, current["revision"]] + sample["path"].split("/")
    suffix_start = len(url_parts) - len(suffix)
    if decoded_path_parts("/".join(url_parts[suffix_start:])) != suffix:
        raise ValueError("artifact catalog contains an untrusted artifact URL")
    base_path = "/".join(url_parts[:suffix_start]) + "/"
    return verify_base_url(sample_url._replace(path=base_path).geturl())


def verify_modular(
    directory: Path, pair_id: str, sequence: int, v2: dict, *,
    required: bool, keys: Path | None, artifact_base_url: str | None,
) -> None:
    """The modular catalog of a release must say the same as the current catalog it was generated with."""
    catalog_path = directory / "catalog-v3.json"
    signature_path = directory / "catalog-v3.sig"
    pointer_path = directory / "active-v3.json"
    files = (catalog_path, signature_path, pointer_path)
    if not required and not any(path.exists() or path.is_symlink() for path in files):
        return
    if not all(path.is_file() for path in files):
        raise ValueError("modular catalog file set is incomplete")
    payload = read_pointer_payload(pointer_path, pair_id, MODULAR_POINTER_SCHEMA, MODULAR_OBJECT_NAMES)
    catalog = read_json(catalog_path)
    if (
        not isinstance(catalog, dict)
        or catalog.get("schemaVersion") != MODULAR_POINTER_SCHEMA
        or catalog.get("catalogSequence") != sequence
        or not isinstance(catalog.get("models"), list)
    ):
        raise ValueError("modular catalog does not match the release pair")
    if catalog.get("mlFeatures") != v2.get("mlFeatures"):
        raise ValueError("modular catalog features diverge from catalog-v2")
    v2_by_id = {model["id"]: model for model in v2["models"]}
    models = catalog["models"]
    if [model.get("id") if isinstance(model, dict) else None for model in models] != sorted(v2_by_id):
        raise ValueError("modular catalog models do not match catalog-v2")
    explicit_base = verify_base_url(artifact_base_url) if artifact_base_url is not None else None
    for model in models:
        current = v2_by_id[model["id"]]
        for field in COMMON_MODEL_FIELDS:
            if model.get(field) != current.get(field):
                raise ValueError(f"modular model {model['id']} diverges from catalog-v2 in {field}")
        parts = verify_parts(model)
        # The reader refuses a part whose capability the recipe lacks, so a catalog never carries one.
        for part in parts:
            needed = {"text": "textEmbedding", "image": "imageEmbedding"}.get(part["role"])
            if needed is not None and needed not in (current.get("capabilities") or []):
                raise ValueError(f"modular {part['role']} part needs a capability that the model lacks")
        full = next((part for part in parts if part["role"] == "full"), None)
        if full is None or full.get("artifacts") != current.get("artifacts"):
            raise ValueError(f"modular model {model['id']} has no full part equal to catalog-v2")
        base = explicit_base if explicit_base is not None else infer_artifact_base(model["id"], current)
        seen: set[str] = set()
        for part in parts:
            verify_artifacts(model["id"], part["revision"], part.get("artifacts"), base, seen)
    if payload["catalogSequence"] != sequence:
        raise ValueError("modular pointer does not match the release pair")
    for item in payload["objects"]:
        file_path = directory / item["name"]
        if (
            not file_path.is_file()
            or file_path.stat().st_size != item["bytes"]
            or file_sha256(file_path) != item["sha256"]
        ):
            raise ValueError(f"modular pointer file mismatch: {item['name']}")
    verify_pinned_signature(catalog_path, signature_path, keys=keys)
    verify_signed_pointer_payload(pointer_path, payload, keys=keys)


def verify_pair(
    directory: Path, expected_pair: str | None = None, *, require_modular: bool = False,
    keys: Path | None = None, artifact_base_url: str | None = None,
) -> tuple[str, int]:
    manifest_path = directory / "release-pair.json"
    pair_id = file_sha256(manifest_path)
    if expected_pair is not None and pair_id != expected_pair:
        raise ValueError("release pair hash mismatch")

    manifest = read_json(manifest_path)
    if not isinstance(manifest, dict):
        raise ValueError("release pair must be an object")
    if manifest.get("schemaVersion") != 1:
        raise ValueError("unsupported release pair schema")
    sequence = manifest.get("catalogSequence")
    if not isinstance(sequence, int) or isinstance(sequence, bool) or not 0 < sequence < 2**64:
        raise ValueError("invalid catalog sequence")

    files = manifest.get("files")
    if (
        not isinstance(files, list)
        or len(files) != len(EXPECTED_FILES)
        or any(not isinstance(item, dict) or not isinstance(item.get("path"), str) for item in files)
        or {item["path"] for item in files} != EXPECTED_FILES
    ):
        raise ValueError("release pair file set is invalid")
    for item in files:
        path = item["path"]
        digest = item.get("sha256")
        size = item.get("bytes")
        if (
            not isinstance(digest, str)
            or SHA256.fullmatch(digest) is None
            or not isinstance(size, int)
            or isinstance(size, bool)
            or size <= 0
        ):
            raise ValueError("release pair digest entry is invalid")
        relative = Path(path)
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError(f"release pair path escapes its directory: {path}")
        file_path = directory / relative
        if not file_path.is_file() or file_path.stat().st_size != size or file_sha256(file_path) != digest:
            raise ValueError(f"release pair file mismatch: {path}")

    v1 = read_json(directory / "catalog-v1.json")
    v2 = read_json(directory / "catalog-v2.json")
    if not isinstance(v1, dict) or not isinstance(v2, dict):
        raise ValueError("catalog root must be an object")
    if v1.get("schemaVersion") != 1 or v2.get("schemaVersion") != 2:
        raise ValueError("catalog schema mismatch")
    v1_models = v1.get("models")
    if (
        not isinstance(v1_models, list)
        or any(not isinstance(model, dict) for model in v1_models)
    ):
        raise ValueError("legacy catalog models are invalid")
    v1_by_id: dict[str, dict] = {}
    for model in v1_models:
        model_id = model.get("id")
        revision = model.get("revision")
        artifacts = model.get("artifacts")
        if (
            not isinstance(model_id, str)
            or MODEL_ID.fullmatch(model_id) is None
            or model_id in v1_by_id
            or not isinstance(revision, str)
            or MODEL_REVISION.fullmatch(revision) is None
            or not isinstance(artifacts, list)
            or not artifacts
        ):
            raise ValueError("legacy catalog model metadata is invalid")
        v1_by_id[model_id] = model
    if v2.get("catalogSequence") != sequence:
        raise ValueError("catalog sequence does not match the release pair")
    models = manifest.get("models")
    v2_models = v2.get("models")
    if (
        not isinstance(models, list)
        or not isinstance(v2_models, list)
        or any(not isinstance(model, dict) for model in models + v2_models)
    ):
        raise ValueError("release pair models are invalid")
    model_ids: set[str] = set()
    for model in v2_models:
        model_id = model.get("id")
        revision = model.get("revision")
        release_sequence = model.get("releaseSequence")
        availability = model.get("availability", "active")
        if (
            not isinstance(model_id, str)
            or MODEL_ID.fullmatch(model_id) is None
            or model_id in model_ids
            or not isinstance(revision, str)
            or MODEL_REVISION.fullmatch(revision) is None
            or not isinstance(release_sequence, int)
            or isinstance(release_sequence, bool)
            or not 0 < release_sequence < 2**64
            or not isinstance(availability, str)
            or availability not in {"active", "retired"}
        ):
            raise ValueError("catalog model metadata is invalid")
        model_ids.add(model_id)
    v2_by_id = {model["id"]: model for model in v2_models}
    for model_id, legacy in v1_by_id.items():
        current = v2_by_id.get(model_id)
        if current is None:
            raise ValueError(f"legacy model {model_id} is missing from catalog-v2")
        if current.get("availability", "active") != "active":
            raise ValueError(f"legacy model {model_id} must map to an active V2 model")
        if (
            current.get("revision") != legacy["revision"]
            or current.get("artifacts") != legacy["artifacts"]
            or current.get("qualification") != legacy.get("qualification")
        ):
            raise ValueError(f"legacy model {model_id} diverges from catalog-v2")
    expected_models = []
    for model in v2_models:
        expected = {"id": model["id"], "revision": model["revision"]}
        if "availability" in model:
            expected["availability"] = model["availability"]
        expected_models.append(expected)
    expected_models.sort(key=lambda model: model["id"])
    if models != expected_models:
        raise ValueError("model revisions do not match the release pair")
    pointer_path = directory / "active-pair.json"
    if pointer_path.exists():
        payload = read_pointer_payload(pointer_path, pair_id, 1, POINTER_OBJECT_NAMES)
        if payload["catalogSequence"] != sequence:
            raise ValueError("active pointer does not match the release pair")
        for item in payload["objects"]:
            file_path = directory / item["name"]
            if (
                not file_path.is_file()
                or file_path.stat().st_size != item["bytes"]
                or file_sha256(file_path) != item["sha256"]
            ):
                raise ValueError(f"active pointer file mismatch: {item['name']}")
    verify_modular(
        directory, pair_id, sequence, v2, required=require_modular, keys=keys, artifact_base_url=artifact_base_url
    )
    return pair_id, sequence


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path, nargs="?")
    parser.add_argument("--expected-pair")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pointer", type=Path)
    mode.add_argument("--modular-pointer", type=Path, help="verify the signature and metadata of a V3 pointer")
    mode.add_argument("--artifact-list", type=Path)
    parser.add_argument("--require-modular", action="store_true", help="require the complete V3 file set in the directory")
    parser.add_argument("--keys", type=Path, help="use this trusted key list for V3 signature verification")
    parser.add_argument(
        "--artifact-base-url",
        help="require this artifact base in artifact-list or modular directory mode",
    )
    arguments = parser.parse_args()
    standalone = arguments.pointer or arguments.modular_pointer or arguments.artifact_list
    if standalone and (arguments.directory is not None or arguments.require_modular):
        parser.error("directory and --require-modular cannot be combined with standalone modes")
    if arguments.keys is not None and (arguments.pointer is not None or arguments.artifact_list is not None):
        parser.error("--keys applies only to V3 signature verification")
    if arguments.artifact_list is not None:
        if arguments.expected_pair is not None:
            parser.error("--artifact-list cannot be combined with --expected-pair")
        base_url = DEFAULT_ARTIFACT_BASE_URL if arguments.artifact_base_url is None else arguments.artifact_base_url
        for row in verify_artifact_list(arguments.artifact_list, base_url):
            print(row)
        return
    if arguments.modular_pointer is not None:
        payload = read_pointer_payload(
            arguments.modular_pointer, arguments.expected_pair, MODULAR_POINTER_SCHEMA, MODULAR_OBJECT_NAMES
        )
        verify_signed_pointer_payload(arguments.modular_pointer, payload, keys=arguments.keys)
        print(f"Verified modular pointer {payload['pairID']} at sequence {payload['catalogSequence']}")
        return
    if arguments.pointer is not None:
        pair_id, sequence = verify_pointer(arguments.pointer, arguments.expected_pair)
        print(f"Verified active pointer {pair_id} at sequence {sequence}")
        return
    if arguments.directory is None:
        parser.error("directory is required unless --pointer is provided")
    pair_id, sequence = verify_pair(
        arguments.directory, arguments.expected_pair, require_modular=arguments.require_modular,
        keys=arguments.keys, artifact_base_url=arguments.artifact_base_url,
    )
    print(f"Verified release pair {pair_id} at sequence {sequence}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        raise SystemExit(" ".join(str(error).splitlines())) from None
