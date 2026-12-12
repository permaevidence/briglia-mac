#!/bin/bash
# Run through the operator's local build slot. No account credentials required.
set -euo pipefail
if [[ $# == 0 ]]; then
  echo "Would run the CI list in a detached worktree and record success for a full SHA."
  exit
fi
[[ $# == 1 && $1 =~ ^[0-9a-f]{40}$ ]] || exit 64
cd "$(dirname "$0")/../.."
expected="v$(<scripts/release/node-version)"
if ! actual=$(node --version) || [[ "$actual" != "$expected" ]]; then
  echo "Pre-promotion requires Node $expected. Put it first on PATH." >&2
  exit 1
fi
export GIT_NO_REPLACE_OBJECTS=1
tmp=$(mktemp -d "${TMPDIR:-/tmp}/briglia-prepromote.XXXXXXXX")
tree="$tmp/tree"
remove_worktree() {
  if [[ -d "$tree" ]]; then git worktree remove --force "$tree"; fi
  rmdir "$tmp"
}
trap remove_worktree EXIT
git worktree add --detach "$tree" "$1"
(
  cd "$tree"
  node scripts/release/prepromote.mjs --record "$1"
)
