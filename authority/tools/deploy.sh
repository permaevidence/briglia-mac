#!/bin/bash
# tools/deploy.sh <product> [--check-live | --deploy <reviewed SHA> [--initialize <new public receipt>]]
# One Worker, one answer key, two independent products. Initialize once.
set +x
set -euo pipefail
cd "$(dirname "$0")/.."
exec node tools/deploy.mjs "$@"
