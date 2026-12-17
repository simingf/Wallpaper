#!/bin/bash
# Brings upstream (cosmolabs-kr/Wallpaper) into the current branch and checks that the Mac
# host still fits: merge, protocol check, build, smoke test. The Mac port only adds files
# (this folder and .github/), so upstream's changes merge without conflicts.
#
# Exit codes: 0 merged and verified (or nothing new), 1 the merge conflicted (aborted, nothing
# changed), 2 merged but the check, build or smoke test failed (the merge commit is kept so
# you can fix the Mac host on top of it).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/.."

git remote get-url upstream >/dev/null 2>&1 || git remote add upstream https://github.com/cosmolabs-kr/Wallpaper.git
git fetch --quiet upstream main || exit 1
if git merge-base --is-ancestor upstream/main HEAD; then echo "already up to date with upstream"; exit 0; fi

echo "merging upstream:"
git log --oneline HEAD..upstream/main
if ! git merge --no-edit upstream/main; then
  git merge --abort
  echo "merge conflict with upstream - resolve by hand: git merge upstream/main" >&2
  exit 1
fi

"$here/build.sh" && "$here/smoke-test.sh" || exit 2   # build.sh runs check-upstream.sh first
echo "upstream merged and verified"
