#!/bin/bash
# Publish the current fork build to the fork's own GitHub release channel.
#
# This runs the local signing path (Apple Development, no notarization), pushes
# the no-licensing branch and its tag to the fork remote, then attaches the
# Sparkle zip + appcast to the GitHub release. The appcast's download URLs point
# at this repo's releases/download/v<version>/, so the tag name must match the
# version exactly.
#
# Usage: scripts/publish-release.sh [version]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH="no-licensing"

[ -f "$ROOT/update-channel.env" ] \
  || { echo "FAILED: run scripts/setup-update-channel.sh first"; exit 1; }
. "$ROOT/update-channel.env"

VERSION="$1"
if [ -z "$VERSION" ]; then
  VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' "$ROOT/project.yml" | head -1)"
fi
[ -n "$VERSION" ] || { echo "FAILED: no version given and project.yml has none"; exit 1; }

# The release commit message records which upstream tag this build tracks.
UPSTREAM_TAG="$(git -C "$ROOT" log -1 --format=%s \
  | sed -n 's/.*(upstream \(v[0-9][^)]*\)).*/\1/p')"
[ -n "$UPSTREAM_TAG" ] \
  || UPSTREAM_TAG="$(git -C "$ROOT" describe --tags --match 'v[0-9]*' --abbrev=0 HEAD 2>/dev/null || echo unknown)"

echo "==> Building and signing $VERSION"
"$ROOT/release.sh" --local --repo "$RELEASE_REPO"

# xcodegen rewrites the generated project with stable object IDs during the
# build. Commit that rewrite so the pushed tag matches the tree that was built.
git -C "$ROOT" add Viaduct.xcodeproj/project.pbxproj
if ! git -C "$ROOT" diff --cached --quiet; then
  git -C "$ROOT" commit -m "Regenerate Xcode project" --quiet
fi

ZIP="$ROOT/dist/Viaduct-$VERSION.zip"
APPCAST="$ROOT/dist/appcast.xml"
[ -f "$ZIP" ] && [ -f "$APPCAST" ] \
  || { echo "FAILED: release artifacts missing ($ZIP / $APPCAST)"; exit 1; }

echo "==> Pushing $BRANCH and v$VERSION"
git -C "$ROOT" push -f fork "$BRANCH"
git -C "$ROOT" tag -f "v$VERSION"
git -C "$ROOT" push -f fork "refs/tags/v$VERSION"

if gh release view "v$VERSION" -R "$RELEASE_REPO" >/dev/null 2>&1; then
  echo "==> Uploading assets to existing release v$VERSION"
  gh release upload "v$VERSION" "$ZIP" "$APPCAST" --clobber -R "$RELEASE_REPO"
else
  echo "==> Creating release v$VERSION"
  gh release create "v$VERSION" "$ZIP" "$APPCAST" \
    -R "$RELEASE_REPO" --target "$BRANCH" --latest \
    --title "Viaduct $VERSION" \
    --notes "Fork build of upstream $UPSTREAM_TAG with the no-licensing patch. Sparkle feed: releases/latest/download/appcast.xml"
fi

echo "==> Published v$VERSION"
echo "    Feed: https://github.com/$RELEASE_REPO/releases/latest/download/appcast.xml"
echo "    Download: https://github.com/$RELEASE_REPO/releases/download/v$VERSION/Viaduct-$VERSION.zip"
