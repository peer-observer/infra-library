#!/usr/bin/env bash
#
# Moves the default bitcoind package (default.nix next to this script) to the
# current tip of Bitcoin Core's master branch, and sets the fake version to the
# latest Bitcoin Core release, so that the nodes keep looking like release
# nodes instead of vXX.99 development builds.
#
# Run by .github/workflows/update-bitcoind.yaml, which opens a pull request
# with the result. It only needs git and sed, so it can be run by hand, too:
#
#   ./pkgs/bitcoind/update.sh
#
# This only follows master. When the default has been pointed somewhere else on
# purpose (a release, a release candidate, a fork), the script leaves it alone:
# someone made that choice, and moving back to master should be one as well.
# Switch gitURL and gitBranch back by hand and the updates resume.

set -euo pipefail

UPSTREAM="https://github.com/bitcoin/bitcoin"
BRANCH="master"
FILE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/default.nix"

# Prints the default value of one of the arguments in default.nix: `null` for
# an unset one and the content of the string otherwise.
current() {
  sed -n -E "s|^  $1 \? \"?([^\",]*)\"?,.*|\1|p" "$FILE"
}

# Tells the workflow what happened. A no-op outside of GitHub Actions.
output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1=$2" >> "$GITHUB_OUTPUT"
  fi
}

old_url="$(current gitURL)"
old_branch="$(current gitBranch)"
old_commit="$(current gitCommit)"
old_version="$(current fakeVersionMajor).$(current fakeVersionMinor)"
if [ "$old_version" = "null.null" ]; then
  old_version="none"
fi

if [[ ! "$old_commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: could not read the current gitCommit from $FILE" >&2
  exit 1
fi

if [ "$old_url" != "$UPSTREAM.git" ] || [ "$old_branch" != "$BRANCH" ]; then
  echo "The default bitcoind is $old_url@$old_branch, not $UPSTREAM.git@$BRANCH."
  echo "Not touching it."
  output changed false
  exit 0
fi

new_commit="$(git ls-remote "$UPSTREAM.git" "refs/heads/$BRANCH" | cut -f1)"
if [[ ! "$new_commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: could not determine the tip of $UPSTREAM.git@$BRANCH" >&2
  exit 1
fi

# The latest release is the highest vMAJOR.MINOR tag. This skips the release
# candidates (v32.0rc1) and the pre-22.0 three-part versions (v0.21.2).
new_version="$(
  git ls-remote --tags --refs "$UPSTREAM.git" 'v*' |
    sed -n -E 's|.*refs/tags/v([0-9]+\.[0-9]+)$|\1|p' |
    sort --version-sort |
    tail -n 1
)"
if [[ ! "$new_version" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "error: could not determine the latest release of $UPSTREAM" >&2
  exit 1
fi

if [ "$new_commit" = "$old_commit" ] && [ "$new_version" = "$old_version" ]; then
  echo "Already at $new_commit, faking v$new_version. Nothing to do."
  output changed false
  exit 0
fi

today="$(date --utc +%Y-%m-%d)"

sed -i -E \
  -e "s|^  fakeVersionMajor \? [^,]*,|  fakeVersionMajor ? \"${new_version%.*}\",|" \
  -e "s|^  fakeVersionMinor \? [^,]*,|  fakeVersionMinor ? \"${new_version#*.}\",|" \
  -e "s|^  # https://.*/commit/[0-9a-f]{40}\$|  # $UPSTREAM/commit/$new_commit|" \
  -e "s|^  gitCommit \? \"[0-9a-f]{40}\",.*|  gitCommit ? \"$new_commit\", # $BRANCH on $today|" \
  "$FILE"

# sed is happy to match nothing and change nothing. Read the file back, so
# that a default.nix that was reshuffled under this script fails loudly here
# instead of as an update that silently never arrives.
if [ "$(current gitCommit)" != "$new_commit" ] ||
  [ "$(current fakeVersionMajor).$(current fakeVersionMinor)" != "$new_version" ] ||
  ! grep -q -x -F "  # $UPSTREAM/commit/$new_commit" "$FILE"; then
  echo "error: failed to rewrite $FILE, did its layout change?" >&2
  exit 1
fi

echo "Bitcoin Core $BRANCH: $old_commit -> $new_commit"
echo "fake version: $old_version -> $new_version"

output changed true
output date "$today"
output old_commit "$old_commit"
output new_commit "$new_commit"
output old_version "$old_version"
output new_version "$new_version"
