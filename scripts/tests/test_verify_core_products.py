"""Exercise the platform build with a fake Xcode and no Swift dependencies."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
GATE = "verify-universal-core.sh"
XCRUN = r'''#!/usr/bin/env python3
from pathlib import Path
import json
import os
import sys
import xml.etree.ElementTree as ET

args = sys.argv[1:]
if "-resolvePackageDependencies" in args:
    assert "-onlyUsePackageVersionsFromResolvedFile" in args
elif args[0] == "xcodebuild":
    assert "-disableAutomaticPackageResolution" in args
    assert "-skipPackagePluginValidation" in args
    name = args[args.index("-scheme") + 1]
    path = Path(".swiftpm/xcode/xcshareddata/xcschemes") / (name + ".xcscheme")
    targets = [entry.attrib["BlueprintIdentifier"] for entry in ET.parse(path).findall(".//BuildableReference")]
    Path("requested").open("a").write(" ".join(targets) + "\n")
    if os.environ.get("OMIT") == "build":
        sys.exit(65)
    bundle = Path(args[args.index("-resultBundlePath") + 1])
    annotations = [
        {"title": f"Target '{item}' in project 'EncryptedMemoriesKit'" + (" (no dependencies)" if item == "GridCore" else "")}
        for target in targets for item in (target, target + "-product") if item != os.environ.get("OMIT")
    ]
    annotations.append({"title": "Target 'PhotosCore' in project 'Unrelated'"})
    bundle.write_text(json.dumps({"result": "succeeded", "subsections": [{"messages": [{"annotations": annotations}]}]}))
else:
    assert args[:3] == ["xcresulttool", "get", "log"]
    print(Path(args[args.index("--path") + 1]).read_text())
'''


class ProductBuildTests(unittest.TestCase):
    def build(self, mode, omit=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "Packages/EncryptedMemoriesKit"
            package.mkdir(parents=True)
            tools = root / "scripts"
            tools.mkdir()
            for name in (GATE, "build-paths.sh", "build-core-products.py"):
                shutil.copy(SCRIPTS / name, tools)
            xcrun = root / "xcrun"
            xcrun.write_text(XCRUN)
            xcrun.chmod(0o755)
            result = subprocess.run(
                ["bash", str(tools / GATE), mode], cwd=root, capture_output=True, text=True,
                env={"PATH": str(root) + os.pathsep + os.environ["PATH"], "HOME": str(root),
                     "ENCRYPTED_MEMORIES_BUILD_ROOT": str(root / "output"), "OMIT": omit})
            self.assertFalse(list(package.rglob("*.xcscheme")), "the build left a generated scheme in the package")
            self.assertTrue((package / "requested").is_file(), result.stderr)
            requested, = (package / "requested").read_text().splitlines()
            return result, requested.split()

    def test_one_build_per_platform_keeps_the_platform_adapters_separate(self):
        ios, mobile = self.build("build-ios")
        macos, desktop = self.build("build-macos")
        self.assertEqual(0, ios.returncode, ios.stderr)
        self.assertEqual(0, macos.returncode, macos.stderr)
        self.assertEqual(set(mobile) - set(desktop), {"TimelineUIKitAdapter", "TimelineUIKitFeature", "MetalGridTextureUIKitAdapter"})
        self.assertEqual(set(desktop) - set(mobile), {"MetalGridTextureAppKitAdapter"})
        self.assertTrue({"PhotosCore", "MetalRenderingCore", "MLSearchFeature", "DeviceRootAppleAdapter"} <= set(mobile))

    def test_xcode_must_build_both_the_product_and_its_module(self):
        for missing in ("PhotosCore-product", "PhotosCore"):
            with self.subTest(missing=missing):
                failed, _ = self.build("build-ios", missing)
                self.assertNotEqual(0, failed.returncode)
                self.assertIn(missing, failed.stderr)
        failed, _ = self.build("build-macos", "build")
        self.assertEqual(65, failed.returncode)


if __name__ == "__main__":
    unittest.main()
