"""Exercise the bootstrap projection's integrity and source checks."""
import importlib.util
import hashlib
import io
import json
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
ACTION = ROOT / ".github/actions/fetch-harn"
spec = importlib.util.spec_from_file_location("projection", ACTION / "vendor/verify-projection.py")
projection = importlib.util.module_from_spec(spec)
spec.loader.exec_module(projection)


class BootstrapProjectionTests(unittest.TestCase):
    def test_windows_style_checkout_preserves_every_recorded_digest(self):
        with tempfile.TemporaryDirectory() as temporary:
            paths = subprocess.check_output(
                ["git", "ls-files", "-z", "--", ".github/actions/fetch-harn/vendor/"],
                cwd=ROOT,
            ).decode().split("\0")
            paths = [path for path in paths if path]
            self.assertTrue(paths, "the tracked projection census must not be empty")
            subprocess.run(
                ["git", "-c", "core.autocrlf=true", "checkout-index", f"--prefix={temporary}/", "--", *paths],
                cwd=ROOT,
                check=True,
            )
            projection.verify(Path(temporary) / ".github/actions/fetch-harn/vendor", None, False)

    def test_changed_and_missing_files_cannot_pass_the_recorded_digest(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "vendor"
            shutil.copytree(ACTION / "vendor", root)
            projection.verify(root, None, False)
            target = root / "scripts/bootstrap-harn.sh"
            target.write_bytes(target.read_bytes() + b"# changed\n")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                projection.verify(root, None, False)
            target.unlink()
            with self.assertRaises(FileNotFoundError):
                projection.verify(root, None, False)

    def test_missing_inventory_and_symlink_are_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "vendor"
            shutil.copytree(ACTION / "vendor", root)
            manifest_path = root / "provenance.json"
            manifest = json.loads(manifest_path.read_text())
            manifest["files"].pop("scripts/bootstrap-harn.sh")
            manifest_path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "file census"):
                projection.verify(root, None, False)
            shutil.copyfile(ACTION / "vendor/provenance.json", manifest_path)
            target = root / "scripts/bootstrap-harn.sh"
            target.unlink()
            target.symlink_to(ACTION / "vendor/scripts/bootstrap-harn.sh")
            with self.assertRaisesRegex(ValueError, "symlink"):
                projection.verify(root, None, False)

    def test_upstream_check_rejects_a_modified_file_even_with_a_new_digest(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "vendor"
            shutil.copytree(ACTION / "vendor", root)
            manifest_path = root / "provenance.json"
            manifest = json.loads(manifest_path.read_text())
            name = "scripts/bootstrap-harn.sh"
            target = root / name
            target.write_bytes(target.read_bytes() + b"# changed\n")
            manifest["files"][name] = hashlib.sha256(target.read_bytes()).hexdigest()
            manifest_path.write_text(json.dumps(manifest))

            def upstream(url, timeout):
                prefix = f"https://raw.githubusercontent.com/burin-labs/harn/{manifest['revision']}/"
                self.assertTrue(url.startswith(prefix))
                self.assertEqual(timeout, 30)
                return io.BytesIO((ACTION / "vendor" / url.removeprefix(prefix)).read_bytes())

            with patch.object(projection.urllib.request, "urlopen", side_effect=upstream):
                with self.assertRaisesRegex(ValueError, "differs from pinned upstream"):
                    projection.verify(root, None, True)


if __name__ == "__main__":
    unittest.main()
