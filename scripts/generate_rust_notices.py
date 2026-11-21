"""Collect the license texts shipped with the locked crates for redistribution."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
# LICENSE in wravery/webview2-rs at edc2caf886175ccaebe86078c9cfe1ae2a187328.
# The corresponding loader is distributed in Microsoft.Web.WebView2 1.0.3800.47.
BINDINGS_LICENSE_SHA256 = "0dcf41516e608bbcb6cdc5229feb7b86fe4a643b85e7df251133c93408fdac73"
NOTICE_NAMES = ("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "UNLICENSE", "NOTICE")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--crate", choices=("core", "windows-webview"), default="core")
    parser.add_argument("--webview-sdk", type=Path, help="Microsoft.Web.WebView2 NuGet package corresponding to the bundled loader")
    parser.add_argument("--bindings-license", type=Path, help="LICENSE from the webview2-rs revision recorded by Cargo")
    args = parser.parse_args()
    crate = ROOT / "rust" / args.crate
    if args.crate == "windows-webview" and not (args.webview_sdk and args.bindings_license):
        parser.error("windows-webview requires --webview-sdk and --bindings-license")
    cargo = shutil.which("cargo") or str(Path.home() / ".cargo/bin/cargo")
    result = subprocess.check_output([
        cargo, "metadata", "--locked", "--offline", "--format-version", "1",
        "--manifest-path", str(crate / "Cargo.toml"),
    ])
    packages = json.loads(result)["packages"]
    texts: dict[str, list[str]] = {}
    for package in sorted(packages, key=lambda item: (item["name"], item["version"])):
        if not package["source"]:
            continue
        folder = Path(package["manifest_path"]).parent
        licenses = sorted(path for path in folder.iterdir()
                          if path.name.upper().startswith(NOTICE_NAMES) and path.is_file())
        if args.crate == "windows-webview" and package["repository"] == "https://github.com/wravery/webview2-rs":
            # These crates omit the workspace MIT license from their registry archives.
            if hashlib.sha256(args.bindings_license.read_bytes()).hexdigest() != BINDINGS_LICENSE_SHA256:
                raise ValueError("Unexpected webview2-rs license bytes")
            licenses = [args.bindings_license]
            if package["name"] == "webview2-com-sys":
                with ZipFile(args.webview_sdk) as sdk:
                    for arch in ("x64", "arm64"):
                        lib = "WebView2LoaderStatic.lib"
                        if (folder / arch / lib).read_bytes() != sdk.read(f"build/native/{arch}/{lib}"):
                            raise ValueError("Supplied WebView2 SDK does not match the linked loader")
                    source = sdk.read("LICENSE.txt").decode("utf-8-sig").splitlines()
                    notice = "\n".join(line.rstrip() for line in source).strip()
                    texts.setdefault(notice, []).append("Microsoft.Web.WebView2 / WebView2LoaderStatic.lib")
        if not licenses:
            raise ValueError(f'Missing license text for {package["name"]}')
        for path in licenses:
            text = path.read_text(encoding="utf-8").strip()
            label = "LICENSE" if path == args.bindings_license else path.name
            texts.setdefault(text, []).append(f'{package["name"]} {package["version"]} / {label}')

    sections = [f"Third-party notices for {'szu-core' if args.crate == 'core' else 'szu-webview'}\n\n"
                "The Rust standard library is copyright The Rust Project Developers. "
                "The toolchain publishes its full library notices at "
                "https://doc.rust-lang.org/std/#copyright-and-licenses.\n"]
    for text, packages in texts.items():
        sections.append("\n".join(packages) + "\n\n" + text + "\n")
    (crate / "THIRD_PARTY_LICENSES.txt").write_text("\n---\n\n".join(sections), encoding="utf-8")


if __name__ == "__main__":
    main()
