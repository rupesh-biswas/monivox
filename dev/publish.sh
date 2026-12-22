#!/bin/zsh
# Publishes the zip in build/ as a release on GitHub. usage: dev/publish.sh <tag>
set -euo pipefail
tag="$1"
cd "${0:A:h:h}"
released="$(gh release list --repo "$GITHUB_REPOSITORY" --limit 1000 --exclude-drafts --json tagName --jq '.[].tagName')"
# A restarted job goes on to the check of the published app.
if grep -qxF "$tag" <<< "$released"; then
    echo "$tag is already published."
    exit
fi
# Jobs can finish in any order, and everybody installs the latest release.
newest="$(print -l -- "$tag" ${(f)released} | sort -V | tail -1)"
[[ "$newest" == "$tag" ]] || { print -u2 "FAILED: $newest is already out, so $tag was not published."; exit 1; }
gh release create "$tag" build/*.zip --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" --title "$tag" --generate-notes --latest
