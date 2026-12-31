#!/bin/bash
set -euo pipefail
python="${PYTHON:-python3.12}"
if ! command -v "$python" >/dev/null; then
    echo "Model setup needs Python 3.12. Set PYTHON to its executable path." >&2
    exit 1
fi
tools=$(cd "$(dirname "$0")" && pwd)

# Keep the environment and raw weights out of the project.
work=$(mktemp -d "${TMPDIR:-/tmp}/Stemwise-models.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
"$python" -m venv "$work/venv"
python="$work/venv/bin/python"
"$python" -m pip install --disable-pip-version-check -q -r "$tools/requirements.txt"
"$python" -B "$tools/export.py" "${CHECKPOINTS:-$work/checkpoints}" "$tools/../../Resources/Models"
