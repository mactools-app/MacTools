"""Exercise source pinning and cache recovery without a network or an Apple SDK."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("prepare_libsodium", ROOT / "scripts/plugins/prepare-libsodium.py")
BUILDER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILDER)


class LibsodiumBuildTests(unittest.TestCase):
    def test_bad_download_is_rejected_before_extraction(self):
        def download(command, **kwargs):
            Path(command[command.index("--output") + 1]).write_bytes(b"unverified")

        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, MACTOOLS_BUILD_OFFLINE="0"), \
                patch.object(BUILDER.subprocess, "run", side_effect=download):
            with self.assertRaisesRegex(RuntimeError, "SHA-256"):
                BUILDER.source_archive(Path(temp))
            self.assertFalse((Path(temp) / BUILDER.ARCHIVE).exists())

    def test_offline_cache_requires_matching_toolchain_and_verified_inputs(self):
        with tempfile.TemporaryDirectory(prefix="checkout with spaces ") as temp, \
                patch.dict(os.environ, MACTOOLS_BUILD_OFFLINE="1"), \
                patch.object(BUILDER.subprocess, "check_output", return_value="Xcode A") as version, \
                patch.object(BUILDER, "build", side_effect=lambda src, out: out.write_bytes(src.read_bytes())):
            dest = Path(temp)
            source = dest / BUILDER.ARCHIVE
            library = dest / "libsodium.a"
            source.write_bytes(b"fixture")
            with patch.object(BUILDER, "SOURCE_SHA256", BUILDER.digest(source)):
                BUILDER.prepare(dest)
                source.unlink()
                BUILDER.prepare(dest)  # CI only caches the library and manifest.
                version.return_value = "Xcode B"
                with self.assertRaises(RuntimeError):
                    BUILDER.prepare(dest)
                source.write_bytes(b"fixture")
                BUILDER.prepare(dest)
                library.write_bytes(b"corrupt")
                BUILDER.prepare(dest)
                self.assertEqual(library.read_bytes(), b"fixture")
                library.unlink()
                source.write_bytes(b"corrupt")
                with self.assertRaises(RuntimeError):
                    BUILDER.prepare(dest)
