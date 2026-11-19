#!/usr/bin/env bash
# Read-only by default; fault-injection flags still require explicit approval.
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
exec ./verify-edge.sh "$@"
