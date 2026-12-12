#!/bin/bash
# Every test runs before stamping, with development policy and no signing identity.
set -euo pipefail
case "${1:-}" in
  --ci|--release) ;;
  "") echo "Would run units, assemble unsigned and check the release configuration."; exit ;;
  *) exit 64 ;;
esac
node scripts/release/check_workflows.mjs
node scripts/release/test/swift-fixtures.mjs --write
swift test --package-path StarterCore -j 2
swift test --package-path App -j 2
if [[ $1 == --ci ]]; then
  (cd authority && npm install --ignore-scripts --no-package-lock && npm test)
  node --test scripts/release/test/*.test.mjs
  bash scripts/release/test/defaults.sh
else
  [[ $(uname -m) == arm64 ]] || { echo "An arm64 runner is required" >&2; exit 1; }
  node scripts/release/stamp.mjs --stamp
fi
scripts/assemble_app.sh release "$PWD/assembly"
scripts/release_config_check.sh "$PWD/assembly/Briglia.app" release --unsigned
if [[ $1 == --release ]]; then
  COPYFILE_DISABLE=1 tar -cf assembly.tar -C assembly Briglia.app assembly.sha256
  node scripts/release/step.mjs build --execute
fi
