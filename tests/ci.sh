#!/usr/bin/env bash
# What GitHub Actions runs: install what the tests need, then run them all.
# Expects the two repos side by side: ./mhnp-db and ./mhnp-pi
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
python -m pip install --quiet --upgrade pip
python -m pip install --quiet -r "$here/tests/requirements.txt"
python -m playwright install --with-deps chromium >/dev/null
export MHNP_PI="${MHNP_PI:-$here/../mhnp-pi}"
python "$here/tests/run_all.py" "$@"
