"""Exercise packaging guardrails without signing anything or touching a device."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
import package


class DistributionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_clean_inputs(self):
        source = self.root / "checkout"
        for folder in ("mac", "ios", "Config"):
            (source / folder).mkdir(parents=True)
        (source / "Config/Receiver.local.xcconfig").touch()
        (source / "mac/Old.xcodeproj").mkdir()
        (source / "ios/project.yml").touch()
        with patch.object(package, "ROOT", source):
            stage = self.root / "stage"
            package.stage_sources(stage)
            files = [str(p.relative_to(stage)) for p in stage.rglob("*") if p.is_file()]
            self.assertEqual(files, ["ios/project.yml"])
            (source / "ios/link").symlink_to(source / "Config")
            with self.assertRaisesRegex(ValueError, "linked source"):
                package.stage_sources(self.root / "stage2")

    def test_unexpected_bundle_contents(self):
        for target, name, extra in (("ios", package.IOS, "embedded.mobileprovision"),
                                    ("mac", package.MAC, "Contents/_CodeSignature/CodeResources")):
            app = self.root / name
            path = app / extra
            path.parent.mkdir(parents=True)
            path.touch()
            with self.assertRaisesRegex(ValueError, extra):
                package.verify(app, target, package.versions())
            path.unlink()
            path.symlink_to(self.root / "missing")
            with self.assertRaisesRegex(ValueError, "Symlink"):
                package.verify(app, target, package.versions())

    def test_debug_map_rejected(self):
        exe = self.root / "example"
        for path in (b"/User" + b"s/example/project", b"/tmp/build/Build/Intermediates.noindex/input.o"):
            exe.write_bytes(b"binary\0" + path + b"\0")
            with self.assertRaisesRegex(ValueError, "Build path"):
                package.check_paths(exe)
        exe.write_bytes(b"binary\0")
        package.check_paths(exe)

    def test_output_guard(self):
        for destination in (self.root, TOOLS / "dist"):
            result = subprocess.run([sys.executable, "-B", TOOLS / "package.py", destination],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertIn("outside the source tree", result.stderr)

    def test_signer_refuses_overwrite_and_ad_hoc(self):
        script = self.root / "sign-mac.sh"
        script.write_bytes((TOOLS / script.name).read_bytes())
        (self.root / "Signed").mkdir()
        for name, message in (("-", "dedicated"), ("Example", "already exists")):
            result = subprocess.run(["/bin/bash", script, name], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)


if __name__ == "__main__":
    unittest.main()
