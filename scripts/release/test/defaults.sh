#!/bin/bash
# No account flags here, even with credentials absent.
set -euo pipefail
cd "$(dirname "$0")/../../.."
for step in authorize build sign verify candidate public stage publish withdraw; do
  node scripts/release/step.mjs "$step" | grep -q '^Would '
done
node scripts/release/step.mjs staging-cleanup 1.2.3 | grep -q '^Would '
node scripts/release/check_releases.mjs | grep -q '^Would '
scripts/release/check_protections.sh | grep -q '^Would '
scripts/release/prepromote.sh | grep -q '^Would '
node scripts/release/prepromote.mjs | grep -q '^Would '
scripts/release/promote.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa v1.2.3 | grep -q '^Would '
scripts/release/promote.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa v1.2.3 --confidential | grep -q '^Would '
for product in briglia-mac briglia-mac-staging; do
  authority/tools/deploy.sh "$product" | grep -q '^Would '
done
