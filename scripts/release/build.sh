#!/bin/bash
# Every test runs before stamping, with development policy and no signing identity.
set -euo pipefail

build_step() {
  case "$1" in
    workflows) node scripts/release/check_workflows.mjs ;;
    fixtures) node scripts/release/test/swift-fixtures.mjs --write ;;
    starter) swift test --package-path StarterCore -j 2 ;;
    app) swift test --package-path App -j 2 ;;
    authority-install) (cd authority && npm install --ignore-scripts --no-package-lock) ;;
    authority-tests) (cd authority && npm test) ;;
    release-tests) node --test scripts/release/test/*.test.mjs ;;
    defaults) bash scripts/release/test/defaults.sh ;;
    assemble) scripts/assemble_app.sh release "$PWD/assembly" ;;
    configuration) scripts/release_config_check.sh "$PWD/assembly/Briglia.app" release --unsigned ;;
    *) exit 64 ;;
  esac
}

case "${1:-}" in
  --ci) exec node scripts/release/prepromote.mjs --ci ;;
  --step) build_step "$2" ;;
  --release)
    for step in workflows fixtures starter app; do build_step "$step"; done
    [[ $(uname -m) == arm64 ]] || { echo "An arm64 runner is required" >&2; exit 1; }
    node scripts/release/stamp.mjs --stamp
    build_step assemble
    build_step configuration
    COPYFILE_DISABLE=1 tar -cf assembly.tar -C assembly Briglia.app assembly.sha256
    node scripts/release/step.mjs build --execute
    ;;
  "") echo "Would run units, assemble unsigned and check the release configuration." ;;
  *) exit 64 ;;
esac
