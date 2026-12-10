#!/usr/bin/env bash
# Preparation is isolated, resumable, and never commits, pushes, or applies.
set -euo pipefail
# Python runs bash helpers, which need the same bash and tools as the other scripts.
source "$(dirname "${BASH_SOURCE[0]}")/lib/platform.sh"

exec python3 "$(dirname "${BASH_SOURCE[0]}")/fbc-onboard.py" "$@"
