#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

cd "${PROJECT_ROOT}"
python3 scripts/prepare_macos_rust.py --check
swift test --package-path . --disable-automatic-resolution
