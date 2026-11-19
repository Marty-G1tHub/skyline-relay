#!/usr/bin/env bash
# Public skyline-relay entry point; retain installed-path compatibility.
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
exec ./deploy-edge.sh "$@"
