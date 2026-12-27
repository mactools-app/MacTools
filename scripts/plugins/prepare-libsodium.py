#!/usr/bin/env python3
"""Build Authenticator's universal static library from a pinned source release."""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

VERSION = "1.0.23"
ARCHIVE = f"libsodium-{VERSION}.tar.gz"
URL = f"https://download.libsodium.org/libsodium/releases/{ARCHIVE}"
SOURCE_SHA256 = "7a43b97568d3a6b6dbfe1ccef8f13a7a0a04d8ec06499c0353014d5bfe47adf4"
TARGETS = {"arm64": "aarch64-apple-darwin23", "x86_64": "x86_64-apple-darwin23"}


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_archive(destination: Path) -> Path:
    archive = destination / ARCHIVE
    if archive.is_file() and digest(archive) == SOURCE_SHA256:
        return archive
    if os.getenv("MACTOOLS_BUILD_OFFLINE") == "1":
        raise RuntimeError(f"Offline build requires a verified {archive}")
    with tempfile.TemporaryDirectory(dir=destination) as temp:
        pending = Path(temp) / ARCHIVE
        subprocess.run(["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--location",
                        "--proto", "=https", "--max-time", "120", "--retry", "2",
                        "--output", str(pending), URL], check=True)
        if digest(pending) != SOURCE_SHA256:
            raise RuntimeError(f"SHA-256 mismatch for {ARCHIVE}")
        pending.replace(archive)
    return archive


def build(archive: Path, output: Path) -> None:
    # Autotools embeds absolute paths in makefiles. Keep its scratch tree outside the checkout.
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CC": "/usr/bin/clang",
           "SDKROOT": subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()}
    if "DEVELOPER_DIR" in os.environ:
        env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]
    with tempfile.TemporaryDirectory(prefix="mactools-sodium-", dir="/tmp") as temp:
        root = Path(temp)
        subprocess.run(["/usr/bin/tar", "-xzf", str(archive)], cwd=root, env=env, check=True)
        source = root / f"libsodium-{VERSION}"
        build_triplet = subprocess.check_output(["/bin/sh", str(next(source.rglob("config.guess")))],
                                                env=env, text=True).strip()
        libraries = []
        for arch, host in TARGETS.items():
            work = root / arch
            work.mkdir()
            flags = f"-arch {arch} -mmacosx-version-min=14.0"
            env.update(CFLAGS=f"-O3 {flags}", LDFLAGS=flags)
            subprocess.run([str(source / "configure"), "--quiet", f"--build={build_triplet}",
                            f"--host={host}", f"--prefix={work}/out", "--enable-minimal",
                            "--disable-shared", "--enable-static"], cwd=work, check=True, env=env)
            subprocess.run(["/usr/bin/make", "-s", "-j4", "install"], cwd=work, check=True, env=env)
            libraries.append(str(work / "out/lib/libsodium.a"))
        subprocess.run(["/usr/bin/lipo", "-create", *libraries, "-output", str(output)], env=env, check=True)
        architectures = subprocess.check_output(["/usr/bin/lipo", "-archs", str(output)], text=True, env=env)
        if set(architectures.split()) != set(TARGETS):
            raise RuntimeError(f"Unexpected libsodium architectures: {architectures.strip()}")


def prepare(destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    library = destination / "libsodium.a"
    manifest = destination / "native-build.json"
    with (destination / "native.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        inputs = {
            "source_sha256": SOURCE_SHA256,
            "script_sha256": digest(Path(__file__)),
            "xcode": subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
            "sdk": subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"], text=True).strip(),
        }
        if library.is_file() and manifest.is_file():
            try:
                if json.loads(manifest.read_text()) == dict(inputs, library_sha256=digest(library)):
                    return
            except ValueError:
                pass  # An interrupted or corrupt cache must be rebuilt.
        archive = source_archive(destination)
        with tempfile.TemporaryDirectory(dir=destination) as pending:
            result = Path(pending) / library.name
            marker = Path(pending) / manifest.name
            build(archive, result)
            marker.write_text(json.dumps(dict(inputs, library_sha256=digest(result)), indent=2) + "\n")
            result.replace(library)
            marker.replace(manifest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", type=Path, required=True)
    prepare(parser.parse_args().destination.resolve())
