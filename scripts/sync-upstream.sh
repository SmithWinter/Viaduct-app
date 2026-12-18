#!/bin/bash
# Rebuild the no-licensing fork on top of the newest upstream release.
#
# Upstream is https://github.com/Wodiom/Viaduct-app (the magicelk235 URL
# redirects there). The fork patch lives in fork/patches/*.patch and is
# re-applied with git am -3, so every release starts from the upstream tag
# instead of carrying a rebased history that drifts.
#
# Conflicts are expected when upstream edits the same files. modify/delete
# conflicts are resolved by keeping the deletion (the patch's intent); any
# remaining conflict stops the run and lists the files.
#
# Usage: scripts/sync-upstream.sh [--publish] [--resume] [upstream-tag]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UPSTREAM_REPO="Wodiom/Viaduct-app"
UPSTREAM_URL="https://github.com/$UPSTREAM_REPO.git"
BRANCH="no-licensing"
PATCH_DIR="$ROOT/fork/patches"
PUBLISH=0
RESUME=0
TAG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --publish) PUBLISH=1; shift ;;
    --resume)  RESUME=1; shift ;;
    v*)        TAG="$1"; shift ;;
    *)         echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -f "$ROOT/update-channel.env" ] \
  || { echo "FAILED: run scripts/setup-update-channel.sh first"; exit 1; }
. "$ROOT/update-channel.env"

if [ "$RESUME" = 0 ]; then
  git -C "$ROOT" remote get-url upstream >/dev/null 2>&1 \
    || git -C "$ROOT" remote add upstream "$UPSTREAM_URL"
  echo "==> Fetching upstream tags"
  git -C "$ROOT" fetch upstream --tags --force

  [ -n "$TAG" ] || TAG="$(git -C "$ROOT" tag -l 'v*' --sort=-v:refname | head -1)"
  [ -n "$TAG" ] || { echo "FAILED: no upstream tag found"; exit 1; }

  [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] \
    || { echo "FAILED: working tree is not clean — commit or stash first"; exit 1; }

  # Remember the previous fork tip: its scripts/, docs/, release.sh and
  # fork/patches are not part of the app patch, so they must be carried over
  # after the rebuild instead of being left behind on the old branch.
  TOOLING_REF="$(git -C "$ROOT" rev-parse --verify -q "$BRANCH" 2>/dev/null || true)"

  echo "==> Rebuilding $BRANCH on $TAG"
  git -C "$ROOT" checkout -B "$BRANCH" "refs/tags/$TAG"

  if ls "$PATCH_DIR"/*.patch >/dev/null 2>&1; then
    if ! git -C "$ROOT" am -3 "$PATCH_DIR"/*.patch; then
      # The patch deletes files upstream has since edited. Keeping the deletion
      # is the fork's intent, so resolve those automatically.
      git -C "$ROOT" status --porcelain | awk '$1=="UD" {print $2}' \
        | while read -r f; do git -C "$ROOT" rm -q -- "$f"; done
      if git -C "$ROOT" status --porcelain | grep -Eq '^(UU|AA|DD|AU|UA|DU|UD)'; then
        echo
        echo "FAILED: these files still conflict and need a decision:"
        git -C "$ROOT" status --porcelain | grep -E '^(UU|AA|DD|AU|UA|DU|UD)'
        echo
        echo "Resolve them, then:"
        echo "  git add -A && GIT_EDITOR=true git am --continue"
        echo "  scripts/sync-upstream.sh --resume"
        exit 3
      fi
      GIT_EDITOR=true git -C "$ROOT" am --continue
    fi
  fi

  if [ -n "$TOOLING_REF" ]; then
    for path in scripts docs release.sh fork .gitignore update-channel.env; do
      if git -C "$ROOT" cat-file -e "$TOOLING_REF:$path" 2>/dev/null; then
        git -C "$ROOT" checkout "$TOOLING_REF" -- "$path"
      fi
    done
  fi
else
  # Resuming after a manual conflict resolution: the branch already carries the
  # upstream tag plus the applied patch.
  TAG="$(git -C "$ROOT" describe --tags --match 'v[0-9]*' --abbrev=0 HEAD 2>/dev/null || true)"
  [ -n "$TAG" ] || { echo "FAILED: could not find the upstream tag under HEAD"; exit 1; }
fi

BASE="$(printf '%s' "$TAG" | sed 's/^v//')"

# Fork build number: <upstream>.<n>, n = existing fork tags for this base + 1.
# Sparkle compares CFBundleVersion numerically, so 2.1.0.1 sorts above 2.1.0.
N="$(git -C "$ROOT" tag -l "v$BASE.*" | wc -l | tr -d ' ')"
BUMP=$((N + 1))
VERSION="$BASE.$BUMP"
while git -C "$ROOT" ls-remote --exit-code --tags fork "refs/tags/v$VERSION" >/dev/null 2>&1; do
  BUMP=$((BUMP + 1))
  VERSION="$BASE.$BUMP"
done
echo "==> Version $VERSION (upstream $TAG)"

FEED="https://github.com/$RELEASE_REPO/releases/latest/download/appcast.xml"
sed -i '' -E 's|^( *MARKETING_VERSION: *).*|\1"'"$VERSION"'"|' "$ROOT/project.yml"
sed -i '' -E 's|^( *SUFeedURL: *).*|\1"'"$FEED"'"|' "$ROOT/project.yml"
sed -i '' -E 's|^( *SUPublicEDKey: *).*|\1"'"$SPARKLE_PUBLIC_ED_KEY"'"|' "$ROOT/project.yml"

(cd "$ROOT" && xcodegen generate --quiet)

git -C "$ROOT" add -A
git -C "$ROOT" commit -m "Release $VERSION (upstream $TAG)" >/dev/null

if [ "$PUBLISH" = 1 ]; then
  "$ROOT/scripts/publish-release.sh" "$VERSION"
else
  "$ROOT/release.sh" --local --repo "$RELEASE_REPO"
fi
