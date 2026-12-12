#!/bin/bash
# scripts/release/promote.sh <reviewed full SHA> vX.Y.Z [--push]
set -eu
exec node "$(dirname "$0")/promote.mjs" "$@"
