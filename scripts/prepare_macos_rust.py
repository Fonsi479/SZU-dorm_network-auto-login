#!/usr/bin/env python3
"""Rebuild or verify the Rust XCFramework consumed by SwiftPM."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "rust/core"
FRAMEWORK = ROOT / "macos/Vendor/CSZUCore.xcframework"
RECORD = ROOT / "macos/Vendor/CSZUCore-build.json"
BUILD = ROOT / "build/rust-macos"
ARCHITECTURES = {"arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"}
DEPLOYMENT_TARGET = "13.0"


def file_hashes(root, files):
    return {
        path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(files)
    }


def source_hashes():
    files = [CORE / "Cargo.toml", CORE / "Cargo.lock", Path(__file__).resolve()]
    files.extend(path for path in (CORE / "src").rglob("*") if path.is_file())
    files.extend(path for path in (CORE / "include").rglob("*") if path.is_file())
    return file_hashes(ROOT, files)


def artifact_hashes():
    return file_hashes(FRAMEWORK, (p for p in FRAMEWORK.rglob("*") if p.is_file()))


def run(argv, **kwargs):
    return subprocess.run(argv, cwd=ROOT, check=True, **kwargs)


def version(argv):
    return run(argv, capture_output=True, text=True).stdout.strip()


def check():
    record = json.loads(RECORD.read_text(encoding="utf-8"))
    if record["sources"] != source_hashes() or record["artifact"] != artifact_hashes():
        raise ValueError("Rust XCFramework differs from recorded inputs or output")


def compact_archive(stage, arch, target, env):
    # Give ld the C entry points as roots so it selects only dependent objects.
    # Localize the other symbols so another Rust library can link into the host.
    extracted_object = stage / f"core-{arch}.o"
    stripped_object = stage / f"core-{arch}-stripped.o"
    library = stage / f"core-{arch}.a"
    run([
        "xcrun", "ld", "-r", "-arch", arch, "-platform_version",
        "macos", DEPLOYMENT_TARGET, DEPLOYMENT_TARGET,
        "-u", "_szu_core_call", "-u", "_szu_core_free",
        "-exported_symbol", "_szu_core_call", "-exported_symbol", "_szu_core_free",
        BUILD / target / "release/libszu_core.a", "-o", extracted_object,
    ], env=env)
    run(["xcrun", "strip", "-x", "-o", stripped_object, extracted_object], env=env)
    run(["xcrun", "ar", "-crs", library, stripped_object], env=env)
    return library


def rebuild():
    cargo = shutil.which("cargo") or Path.home() / ".cargo/bin/cargo"
    rustc = Path(cargo).with_name("rustc")
    env = dict(os.environ)
    rust_src = version([rustc, "--print", "sysroot"])
    rust_cache = Path(env.get("CARGO_HOME", Path.home() / ".cargo")).resolve()
    # Keep private checkout and Cargo cache paths out of the shipped archive.
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join([
        f"--remap-path-prefix={ROOT}=/szunet",
        f"--remap-path-prefix={rust_cache}=/cargo",
        f"--remap-path-prefix={rust_src}=/rustc",
    ])
    env["MACOSX_DEPLOYMENT_TARGET"] = DEPLOYMENT_TARGET
    env["ZERO_AR_DATE"] = "1"
    sources = source_hashes()
    BUILD.mkdir(parents=True, exist_ok=True)
    FRAMEWORK.parent.mkdir(parents=True, exist_ok=True)

    for target in ARCHITECTURES.values():
        run([
            cargo, "build", "--locked", "--release", "--manifest-path", CORE / "Cargo.toml",
            "--target-dir", BUILD, "--target", target,
        ], env=env)

    with tempfile.TemporaryDirectory(prefix="xcframework-", dir=BUILD) as folder:
        stage = Path(folder)
        headers = stage / "include"
        headers.mkdir()
        shutil.copyfile(CORE / "include/szu_core.h", headers / "szu_core.h")
        (headers / "module.modulemap").write_text(
            'module CSZUCore {\n    header "szu_core.h"\n    export *\n}\n', encoding="utf-8"
        )
        library = stage / "libszu_core.a"
        run([
            "xcrun", "lipo", "-create", "-output", library,
            *(compact_archive(stage, arch, target, env) for arch, target in ARCHITECTURES.items()),
        ])
        if set(version(["xcrun", "lipo", library, "-archs"]).split()) != set(ARCHITECTURES):
            raise ValueError("Rust archive is missing a required macOS architecture")
        candidate = stage / FRAMEWORK.name
        run([
            "xcodebuild", "-create-xcframework", "-library", library,
            "-headers", headers, "-output", candidate,
        ])
        if sources != source_hashes():
            raise ValueError("Rust source changed during compilation; rebuild the XCFramework")
        for source in candidate.rglob("*"):
            if source.is_file():
                destination = FRAMEWORK / source.relative_to(candidate)
                destination.parent.mkdir(parents=True, exist_ok=True)
                os.replace(source, destination)

    record = {
        "rustc": version([rustc, "--version", "--verbose"]),
        "cargo": version([cargo, "--version"]),
        "xcode": version(["xcodebuild", "-version"]),
        "macOSDeploymentTarget": DEPLOYMENT_TARGET,
        "targets": list(ARCHITECTURES.values()),
        "sources": sources,
        "artifact": artifact_hashes(),
    }
    RECORD.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify the tracked artifact without Cargo")
    args = parser.parse_args()
    try:
        if not args.check:
            rebuild()
        check()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\nRun python3 scripts/prepare_macos_rust.py after changing Rust sources.\n")
    print("Rust XCFramework source and artifact fingerprints verified")


if __name__ == "__main__":
    main()
