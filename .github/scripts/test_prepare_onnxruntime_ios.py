import base64
import hashlib
import importlib.util
import io
import json
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("prepare_onnxruntime_ios", Path(__file__).with_name("prepare_onnxruntime_ios.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class PrepareOnnxruntimeIosTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="animeko-ort-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / "source"
        self.source.mkdir()
        (self.source / "objectivec").mkdir()
        (self.source / "objectivec/ort_env.mm").write_bytes(b"// Objective-C source\n")
        (self.source / "LICENSE").write_text("MIT\n")
        (self.source / "VERSION_NUMBER").write_text(module.VERSION)
        module.git(self.source, "init", "--quiet")
        module.git(self.source, "add", ".")
        module.git(self.source, "-c", "user.name=Test", "-c", "user.email=test@localhost",
                   "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "Fixture")
        commit = module.git(self.source, "rev-parse", "HEAD")
        self.commit_patch = patch.object(module, "SOURCE_COMMIT", commit)
        self.commit_patch.start()
        self.addCleanup(self.commit_patch.stop)
        self.package = self.root / "runtime.nupkg"

    def package_fixture(self, missing_simulator=False, bad_path=False, commit=None):
        content = io.BytesIO()
        libraries = []
        with zipfile.ZipFile(content, "w") as archive:
            for identifier, variant in [("ios-arm64", None), ("ios-arm64_x86_64-simulator", "simulator")]:
                if variant and missing_simulator:
                    continue
                library = {"LibraryIdentifier": identifier, "SupportedPlatform": "ios",
                           "BinaryPath": "onnxruntime.framework/onnxruntime"}
                if variant:
                    library["SupportedPlatformVariant"] = variant
                libraries.append(library)
                prefix = f"onnxruntime.xcframework/{identifier}/onnxruntime.framework"
                archive.writestr(f"{prefix}/onnxruntime", b"Mach-O fixture")
                archive.writestr(f"{prefix}/Headers/onnxruntime_c_api.h", "#define ORT_API_VERSION 22\n")
            archive.writestr("onnxruntime.xcframework/Info.plist", plistlib.dumps({"AvailableLibraries": libraries}))
            if bad_path:
                archive.writestr("onnxruntime.xcframework/ios-arm64/../../escape", "bad")
        with zipfile.ZipFile(self.package, "w") as archive:
            archive.writestr("runtimes/ios/native/onnxruntime.xcframework.zip", content.getvalue())
            archive.writestr("LICENSE", "MIT\n")
            archive.writestr("Microsoft.ML.OnnxRuntime.nuspec", f"""
                <package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata>
                <version>{module.VERSION}</version><repository commit="{commit or module.SOURCE_COMMIT}"/>
                </metadata></package>""")
        digest = base64.b64encode(hashlib.sha512(self.package.read_bytes()).digest()).decode()
        self.digest_patch = patch.object(module, "PACKAGE_SHA512", digest)
        self.digest_patch.start()
        self.addCleanup(self.digest_patch.stop)

    def assert_prepared_specs_clone_and_archive_contents(self):
        self.package_fixture()
        repo = module.prepare_specs(self.package, self.source, self.root / "prepared")
        clone = self.root / "clone"
        subprocess.run(["git", "clone", "--quiet", repo.as_uri(), str(clone)], check=True)
        self.assertEqual({"onnxruntime-c", "onnxruntime-objc", "Sentry", "VLCKit"}, {p.name for p in (clone / "Specs").iterdir()})
        vlc = json.loads((clone / "Specs/VLCKit" / module.VLC_VERSION / "VLCKit.podspec.json").read_text())
        self.assertEqual("4.0.0.20261109", vlc["version"])
        self.assertEqual("1fec7232f88e706f44d9a015133e08d742166eb2666cb44915c9f570bf339463", vlc["source"]["sha256"])
        self.assertEqual("VLCKit.xcframework", vlc["ios"]["vendored_frameworks"])
        self.assertIn("/unstable/VLCKit-4.0-20261109-1916.zip", vlc["source"]["http"])
        sentry = json.loads((clone / "Specs/Sentry" / module.SENTRY_VERSION / "Sentry.podspec.json").read_text())
        self.assertEqual(module.SENTRY_VERSION, sentry["version"])
        self.assertEqual(module.SENTRY_VERSION, sentry["source"]["tag"])
        for name in ["onnxruntime-c", "onnxruntime-objc"]:
            spec = json.loads((clone / "Specs" / name / module.VERSION / f"{name}.podspec.json").read_text())
            self.assertEqual(module.VERSION, spec["version"])
            archive = self.root / "prepared/archives" / f"{name}-{module.VERSION}.zip"
            self.assertEqual(archive.resolve().as_uri(), spec["source"]["http"])
            self.assertEqual(hashlib.sha256(archive.read_bytes()).hexdigest(), spec["source"]["sha256"])
            with zipfile.ZipFile(archive) as contents:
                if name == "onnxruntime-c":
                    self.assertIn("onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime", contents.namelist())
                    self.assertIn("onnxruntime.xcframework/ios-arm64_x86_64-simulator/onnxruntime.framework/onnxruntime", contents.namelist())
                    self.assertIn("Headers/onnxruntime_c_api.h", contents.namelist())
                else:
                    self.assertEqual(b"// Objective-C source\n", contents.read("objectivec/ort_env.mm"))

        specs = {json.loads(p.read_text())["name"]: json.loads(p.read_text()) for p in (clone / "Specs").rglob("*.podspec.json")}

        def dependencies(spec):
            yield from spec.get("dependencies", {})
            for subspec in spec.get("subspecs", []):
                yield from dependencies(subspec)

        for spec in specs.values():
            for dependency in dependencies(spec):
                self.assertIn(dependency.split("/")[0], specs)

    def test_prepares_cloneable_specs_with_verified_local_archives_and_both_slices(self):
        self.assert_prepared_specs_clone_and_archive_contents()

    def test_prepares_cloneable_specs_through_a_directory_alias(self):
        target = self.root / "physical"
        target.mkdir()
        alias = self.root / "alias"
        if sys.platform == "win32":
            import _winapi
            _winapi.CreateJunction(str(target), str(alias))
        else:
            alias.symlink_to(target, target_is_directory=True)
        self.assertNotEqual(alias.absolute(), alias.resolve())
        self.root = alias
        self.assert_prepared_specs_clone_and_archive_contents()

    def test_uses_the_built_vlckit_archive_for_the_ios_pod(self):
        self.package_fixture()
        vlckit = self.root / "VLCKit.zip"
        with zipfile.ZipFile(vlckit, "w") as archive:
            library = {
                "LibraryIdentifier": "ios-arm64",
                "LibraryPath": "VLCKit.framework",
                "SupportedArchitectures": ["arm64"],
                "SupportedPlatform": "ios",
            }
            archive.writestr("VLCKit.xcframework/Info.plist", plistlib.dumps({"AvailableLibraries": [library]}))
            archive.writestr("VLCKit.xcframework/ios-arm64/VLCKit.framework/VLCKit", b"Mach-O fixture")
        repo = module.prepare_specs(self.package, self.source, self.root / "prepared", vlckit_archive=vlckit)
        spec = json.loads((repo / "Specs/VLCKit" / module.VLC_VERSION / "VLCKit.podspec.json").read_text())
        self.assertEqual(
            {"http": vlckit.resolve().as_uri(), "sha256": hashlib.sha256(vlckit.read_bytes()).hexdigest()},
            spec["source"],
        )

    def test_rejects_modified_sentry_podspec(self):
        self.package_fixture()
        podspecs = self.root / "podspecs"
        shutil.copytree(module.PODSPEC_DIRECTORY, podspecs)
        with (podspecs / "Sentry.podspec.json").open("a", encoding="utf-8") as stream:
            stream.write(" ")
        with self.assertRaisesRegex(ValueError, "Sentry podspec SHA256 mismatch"):
            module.prepare_specs(self.package, self.source, self.root / "prepared", podspecs)

    def test_accepts_sentry_podspec_with_windows_checkout_line_endings(self):
        self.package_fixture()
        podspecs = self.root / "podspecs"
        shutil.copytree(module.PODSPEC_DIRECTORY, podspecs)
        sentry = podspecs / "Sentry.podspec.json"
        sentry.write_bytes(sentry.read_text(encoding="utf-8").replace("\n", "\r\n").encode("utf-8"))
        repo = module.prepare_specs(self.package, self.source, self.root / "prepared", podspecs)
        self.assertTrue((repo / "Specs/Sentry" / module.SENTRY_VERSION / "Sentry.podspec.json").is_file())

    def test_rejects_a_corrupted_nuget_package(self):
        self.package_fixture()
        with self.package.open("ab") as stream:
            stream.write(b"corrupt")
        with self.assertRaisesRegex(ValueError, "SHA512 mismatch"):
            module.prepare_specs(self.package, self.source, self.root / "prepared")

    def test_rejects_a_different_source_commit_in_the_nuget_metadata(self):
        self.package_fixture(commit="0" * 40)
        with self.assertRaisesRegex(ValueError, "source commit mismatch"):
            module.verify_package(self.package)

    def test_rejects_modified_objective_c_sources(self):
        self.package_fixture()
        (self.source / "objectivec/ort_env.mm").write_text("changed")
        with self.assertRaisesRegex(ValueError, "pristine"):
            module.prepare_specs(self.package, self.source, self.root / "prepared")

    def test_rejects_missing_simulator_framework(self):
        self.package_fixture(missing_simulator=True)
        with self.assertRaisesRegex(ValueError, "device and simulator"):
            module.prepare_specs(self.package, self.source, self.root / "prepared")

    def test_rejects_paths_outside_the_framework(self):
        self.package_fixture(bad_path=True)
        with self.assertRaisesRegex(ValueError, "Invalid path"):
            module.prepare_specs(self.package, self.source, self.root / "prepared")
        self.assertFalse((self.root / "prepared/escape").exists())


if __name__ == "__main__":
    unittest.main()
