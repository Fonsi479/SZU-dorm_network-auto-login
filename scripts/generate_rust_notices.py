"""Collect the license texts shipped with the locked crates for redistribution."""

import json
from pathlib import Path
import shutil
import subprocess


ROOT = Path(__file__).resolve().parents[1]
CRATE = ROOT / "rust" / "core"
NOTICE_NAMES = ("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "UNLICENSE", "NOTICE")


def main() -> None:
    cargo = shutil.which("cargo") or str(Path.home() / ".cargo/bin/cargo")
    result = subprocess.check_output([
        cargo, "metadata", "--locked", "--offline", "--format-version", "1",
        "--manifest-path", str(CRATE / "Cargo.toml"),
    ])
    packages = json.loads(result)["packages"]
    texts: dict[str, list[str]] = {}
    for package in sorted(packages, key=lambda item: (item["name"], item["version"])):
        if not package["source"]:
            continue
        folder = Path(package["manifest_path"]).parent
        licenses = sorted(path for path in folder.iterdir()
                          if path.name.upper().startswith(NOTICE_NAMES) and path.is_file())
        if not licenses:
            raise ValueError(f'Missing license text for {package["name"]}')
        for path in licenses:
            text = path.read_text(encoding="utf-8").strip()
            texts.setdefault(text, []).append(f'{package["name"]} {package["version"]} / {path.name}')

    sections = ["Third-party notices for szu-core\n\n"
                "The Rust standard library is copyright The Rust Project Developers. "
                "The toolchain publishes its full library notices at "
                "https://doc.rust-lang.org/std/#copyright-and-licenses.\n"]
    for text, packages in texts.items():
        sections.append("\n".join(packages) + "\n\n" + text + "\n")
    (CRATE / "THIRD_PARTY_LICENSES.txt").write_text("\n---\n\n".join(sections), encoding="utf-8")


if __name__ == "__main__":
    main()
