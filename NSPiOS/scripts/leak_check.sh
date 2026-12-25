#!/usr/bin/env bash
# Bricht ab, wenn in einem Ordner etwas auf das Repo hinweist, in dem gebaut wurde (Besitzer, Pfad, Commit).
#   leak_check.sh <Ordner> [weitere Suchbegriffe …]
set -euo pipefail
DIR=$1; shift
REPO=${GITHUB_REPOSITORY:-}
terms=("$@" "$(git rev-parse HEAD | cut -c1-12)")
if [ -n "$REPO" ]; then terms+=("${REPO%%/*}" "${REPO##*/}/${REPO##*/}"); fi
bad=0
for t in "${terms[@]}"; do
  [ -n "$t" ] || continue
  # die Begriffe selbst kommen nicht ins Log
  hits=$(grep -rlaiF -e "$t" "$DIR" || true)
  if [ -n "$hits" ]; then echo "::error::Hinweis auf das Repo in:"; echo "$hits" | head -20; bad=1; fi
  names=$(cd "$DIR" && find . | grep -iF -e "$t" || true)
  if [ -n "$names" ]; then echo "::error::Hinweis auf das Repo in einem Dateinamen"; bad=1; fi
done
[ "$bad" = 0 ] || exit 1
echo "leak_check: $(basename "$DIR") sauber (${#terms[@]} Begriffe)"
