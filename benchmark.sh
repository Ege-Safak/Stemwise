#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

python=.build/reference/bin/python
if [[ ! -x "$python" ]]; then
    echo "Set up the reference environment and Zeno files per Docs/Benchmarks.md." >&2
    exit 1
fi
exec "$python" -u Tools/Models/benchmark.py
