#!/bin/bash
# scripts/release/promote.sh <reviewed full SHA> <vX.Y.Z|staging-vX.Y.Z> [--push|--tag-only] [--confidential]
set -eu
exec node "$(dirname "$0")/promote.mjs" "$@"
