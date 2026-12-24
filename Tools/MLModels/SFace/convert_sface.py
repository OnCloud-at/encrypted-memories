"""Convert the pinned SFace ONNX file into the Core ML artifact that the app loads.

The weights stay as they are; only the file format and the number format (16-bit floats) change. The script
reads local files and downloads nothing. The source directory holds `face_recognition_sface_2021dec.onnx` and
`LICENSE` of `models/face_recognition_sface` at SOURCE_REVISION.

    cd Tools/MLModels/SFace
    python3.13 -m venv .venv
    .venv/bin/pip install -r requirements.lock
    .venv/bin/python convert_sface.py /absolute/path/to/source /absolute/path/to/output

The output directory gets `distribution/`: the model directory of the release candidate. Its `LICENSE.txt` is also
the notice file of the candidate (see `Tools/MLModels/README.md`).
"""

import argparse
import hashlib
from importlib.metadata import version
import json
from pathlib import Path
import shutil
import subprocess
import sys

import coremltools as ct
import numpy as np
import onnx
from onnx2torch import convert as torch_model
import onnxruntime
from PIL import Image
import torch

SOURCE_REPOSITORY = "https://github.com/opencv/opencv_zoo"
SOURCE_REVISION = "48b10fa505aeb51fbd127fc60a5c660040e823b7"
MODEL_FILE = "face_recognition_sface_2021dec.onnx"
SOURCE_SHA256 = {
    MODEL_FILE: "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79",
    "LICENSE": "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
}
LICENSE_HEADER = f"""SFace face recognition model
Source: {SOURCE_REPOSITORY}/tree/{SOURCE_REVISION}/models/face_recognition_sface
Licensed under the Apache License, Version 2.0 (below).
Change: converted from ONNX to Core ML with 16-bit floats for Encrypted Memories.

"""
RELEASE_MANIFEST = {
    "schemaVersion": 1,
    "modelID": "sface-face-embedder",
    "compatibilityKey": "sface-face-embedding-v1",
    "sourceRevision": SOURCE_REVISION,
    "descriptorVersion": 1,
    "embeddingDimension": 128,
    "role": "regionEmbedder",
    "capabilities": ["regionEmbedding"],
    "licenseIdentifier": "Apache-2.0",
}
SIDE = 112
MINIMUM_COSINE = 0.999


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def convert(source: Path, output: Path) -> None:
    for name, expected in SOURCE_SHA256.items():
        if sha256(source / name) != expected:
            sys.exit(f"{name} is not the pinned file")

    work, distribution = output / "work", output / "distribution"
    for directory in (work, distribution):
        shutil.rmtree(directory, ignore_errors=True)
        directory.mkdir(parents=True)

    model = torch_model(onnx.load(str(source / MODEL_FILE))).eval()
    with torch.no_grad():
        traced = torch.jit.trace(model, torch.zeros(1, 3, SIDE, SIDE))
    converted = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
        # The model takes RGB pixels from 0 to 255.
        inputs=[ct.ImageType(name="image", shape=(1, 3, SIDE, SIDE), color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="embedding")],
    )
    converted.short_description = "SFace face recognition model"
    converted.license = "Apache-2.0"
    single, package = work / "single.mlpackage", work / "SFace.mlpackage"
    converted.save(str(single))
    # The app loads a function by its name, and only this format has named functions.
    functions = ct.utils.MultiFunctionDescriptor()
    functions.add_function(str(single), src_function_name="main", target_function_name="image")
    functions.default_function_name = "image"
    ct.utils.save_multifunction(functions, str(package))

    # The converted model must give the vector of the original file for the same pixels.
    pixels = np.random.default_rng(0).integers(0, 256, size=(SIDE, SIDE, 3), dtype=np.uint8)
    original = onnxruntime.InferenceSession(str(source / MODEL_FILE)).run(
        None, {"data": pixels.transpose(2, 0, 1)[None].astype(np.float32)}
    )[0].ravel()
    result = ct.models.MLModel(str(package)).predict({"image": Image.fromarray(pixels)})["embedding"].ravel()
    cosine = float(original @ result / (np.linalg.norm(original) * np.linalg.norm(result)))
    if not cosine >= MINIMUM_COSINE:
        sys.exit(f"The converted model differs from the original: cosine {cosine}")

    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(distribution)], check=True)
    (distribution / "LICENSE.txt").write_text(LICENSE_HEADER + (source / "LICENSE").read_text())
    files = [
        {"path": str(path.relative_to(distribution)), "bytes": path.stat().st_size, "sha256": sha256(path)}
        for path in sorted(distribution.rglob("*"))
        if path.is_file()
    ]
    artifact_manifest = {
        "schema_version": 1,
        "revision": SOURCE_REVISION,
        "tools": {name: version(name) for name in ("coremltools", "numpy", "onnx", "onnx2torch", "torch")},
        "files": files,
    }
    for name, manifest in (("artifact-manifest.json", artifact_manifest), ("release-manifest.json", RELEASE_MANIFEST)):
        (distribution / name).write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"cosine {cosine:.6f}, {sum(file['bytes'] for file in files)} bytes in {distribution}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    arguments = parser.parse_args()
    convert(arguments.source.resolve(), arguments.output.resolve())
