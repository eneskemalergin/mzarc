#!/usr/bin/env bash
# Creates or checks bench/venv, the Python environment the report and figure scripts run in.
#
#   bash bench/setup.sh
#
# The environment is ignored by git and holds only the pinned plotting packages. The mzarc
# build, its tests, and the benchmark measurements do not use Python.

set -euo pipefail

readonly MATPLOTLIB_VERSION=3.11.2
readonly NUMPY_VERSION=2.5.4
readonly PILLOW_VERSION=13.0.0

bench_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly venv="$bench_dir/venv"

check() {
    "$venv/bin/python" -I -c '
import sys
import matplotlib, numpy, PIL
want = tuple(sys.argv[1:])
got = (matplotlib.__version__, numpy.__version__, PIL.__version__)
sys.exit(0 if got == want else 1)
' "$MATPLOTLIB_VERSION" "$NUMPY_VERSION" "$PILLOW_VERSION"
}

if [[ -x "$venv/bin/python" ]] && check 2>/dev/null; then
    echo "ok: bench/venv (matplotlib $MATPLOTLIB_VERSION, numpy $NUMPY_VERSION, pillow $PILLOW_VERSION)"
    exit 0
fi
for command in uv python3; do
    if ! command -v "$command" >/dev/null; then
        echo "error: $command is required to create bench/venv" >&2
        exit 1
    fi
done
if [[ ! -x "$venv/bin/python" ]]; then
    uv venv --quiet --python "$(command -v python3)" "$venv"
fi
uv pip install --quiet --python "$venv/bin/python" \
    "matplotlib==$MATPLOTLIB_VERSION" "numpy==$NUMPY_VERSION" "pillow==$PILLOW_VERSION"
check
echo "ok: bench/venv (matplotlib $MATPLOTLIB_VERSION, numpy $NUMPY_VERSION, pillow $PILLOW_VERSION)"
