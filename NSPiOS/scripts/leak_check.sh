#!/usr/bin/env bash
# Fails if anything in a folder points to the repo it was built in (owner, path, commit).
#   leak_check.sh <folder> [further search terms …]
set -euo pipefail
DIR=$1; shift
REPO=${GITHUB_REPOSITORY:-}
terms=("$@" "$(git rev-parse HEAD | cut -c1-12)")
if [ -n "${GITHUB_REPOSITORY_ID:-}" ]; then terms+=("$GITHUB_REPOSITORY_ID"); fi
if [ -n "$REPO" ]; then terms+=("${REPO%%/*}" "${REPO##*/}/${REPO##*/}"); fi
bad=0
for t in "${terms[@]}"; do
  [ -n "$t" ] || continue
  # the terms themselves do not go into the log
  hits=$(grep -rlaiF -e "$t" "$DIR" || true)
  if [ -n "$hits" ]; then echo "::error::points to the repo:"; echo "$hits" | head -20; bad=1; fi
  names=$(cd "$DIR" && find . | grep -iF -e "$t" || true)
  if [ -n "$names" ]; then echo "::error::a file name points to the repo"; bad=1; fi
done
[ "$bad" = 0 ] || exit 1
echo "leak_check: $(basename "$DIR") clean (${#terms[@]} terms)"
