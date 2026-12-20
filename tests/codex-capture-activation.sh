#!/usr/bin/env bash
set -euo pipefail
: "${OBSIDIAN_PUBLIC_CLIENT_SOURCE:?point to the public obsidian-mcp packaged-pin source checkout}"
export PYTHONDONTWRITEBYTECODE=1
# The suite drives the packed client through this same interpreter, so an older
# one fails activation with "unsupported public runtime" and hides the real
# reason. Refuse up front instead (#296).
if ! "$(command -v python3)" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)'; then
  echo "codex-capture-activation: Python 3.11 or newer is required; python3 is $(python3 -V 2>&1)" >&2
  exit 2
fi
exec python3 -B "$(cd "$(dirname "$0")" && pwd)/codex-capture-activation.test.py" "$@"
