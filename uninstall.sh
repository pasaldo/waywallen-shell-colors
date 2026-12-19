#!/usr/bin/env bash
# Atajo para revertir la instalación de waywallen-shell-colors.
# Equivale a: ./install.sh --uninstall [--purge] [--dry-run]
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"

exec bash "$ROOT_DIR/install.sh" --uninstall "$@"
