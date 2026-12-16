#!/usr/bin/env python3
"""Build a list of Swift package products together. Run from the package directory."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


def write_scheme(file, products):
    scheme = ET.Element("Scheme", version="1.7")
    action = ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entries = ET.SubElement(action, "BuildActionEntries")
    for name in products:
        entry = ET.SubElement(entries, "BuildActionEntry", buildForRunning="YES")
        ET.SubElement(entry, "BuildableReference", BuildableIdentifier="primary", BlueprintIdentifier=name,
                      BuildableName=name, BlueprintName=name, ReferencedContainer="container:")
    ET.SubElement(scheme, "LaunchAction", buildConfiguration="Debug")
    ET.ElementTree(scheme).write(file, encoding="utf-8", xml_declaration=True)
    file.flush()


def require_products(log, products):
    # Xcode can silently ignore an unknown scheme entry. Even a warm build lists the product and
    # the module in the dependency graph. A module alone can be a dependency of another product.
    titles = {note["title"].removesuffix(" (no dependencies)") for section in log.get("subsections", [])
              for message in section.get("messages", []) for note in message.get("annotations", [])}
    missing = [target for name in products for target in (name, name + "-product")
               if f"Target '{target}' in project 'EncryptedMemoriesKit'" not in titles]
    if log.get("result") != "succeeded" or missing:
        sys.exit(f"[core-gate] Incomplete Xcode build. Missing targets: {', '.join(missing)}")


def main():
    separator = sys.argv.index("--")
    products, options = sys.argv[1:separator], sys.argv[separator + 1:]
    if not products or len(products) != len(set(products)):
        sys.exit("[core-gate] Specify a nonempty list of distinct package products.")
    schemes = Path(".swiftpm/xcode/xcshareddata/xcschemes")
    schemes.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=schemes, prefix="Verify-", suffix=".xcscheme") as scheme, \
            tempfile.TemporaryDirectory() as output:
        write_scheme(scheme, products)
        bundle = Path(output) / "build.xcresult"
        subprocess.run(["xcrun", "xcodebuild", "-scheme", Path(scheme.name).stem, *options,
                        "-resultBundlePath", bundle, "build"], check=True)
        log = subprocess.check_output(["xcrun", "xcresulttool", "get", "log", "--type", "build", "--path", bundle])
        require_products(json.loads(log), products)
        print(f"[core-gate] Verified {len(products)} package products: {', '.join(products)}")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
