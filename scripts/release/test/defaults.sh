#!/bin/bash
# No account flags here, even with credentials absent.
set -euo pipefail
cd "$(dirname "$0")/../../.."
for step in authorize build sign verify candidate public publish withdraw; do
  node scripts/release/step.mjs "$step" | grep -q '^Would '
done
scripts/release/check_protections.sh | grep -q '^Would '
scripts/release/promote.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa v1.2.3 | grep -q '^Would '
for product in briglia-mac briglia-mac-staging; do
  authority/tools/deploy.sh "$product" | grep -q '^Would '
done
