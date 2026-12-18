#!/bin/bash
# Point Viaduct's Sparkle updater at the fork's own release channel.
#
# Sparkle trusts an update when EITHER the archive's EdDSA signature matches the
# public key embedded in the running app, OR the new bundle's Apple code-signing
# identity matches the old one. The upstream build embeds Wodiom's public key and
# points at Wodiom's feed, so a fork that keeps those values silently replaces
# itself with the official app (and loses the no-licensing patch). This script
# switches the app to a key we own and a feed we publish.
#
# Usage: scripts/setup-update-channel.sh [owner/name]
#        (default: SmithWinter/Viaduct-app)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$1"
[ -n "$REPO" ] || REPO="SmithWinter/Viaduct-app"
case "$REPO" in
  */*) ;;
  *) echo "usage: $0 owner/name" >&2; exit 2 ;;
esac

GEN_KEYS="$ROOT/build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys"
if [ ! -x "$GEN_KEYS" ]; then
  echo "==> Resolving Sparkle package tools"
  (cd "$ROOT" && xcodebuild -project Viaduct.xcodeproj -scheme Viaduct \
    -derivedDataPath build -resolvePackageDependencies >/dev/null)
fi
[ -x "$GEN_KEYS" ] || { echo "FAILED: generate_keys not found at $GEN_KEYS"; exit 1; }

# Sparkle keeps the private key as a generic password with service
# https://sparkle-project.org. Older releases used the user name as the account
# (this Mac: "vibebookworm"); newer ones default to "ed25519". The public key is
# stored in the item's comment, so it can be read without unlocking the secret.
ACCT="$(security find-generic-password -s https://sparkle-project.org 2>/dev/null \
  | sed -n 's/.*"acct"<blob>="\(.*\)"/\1/p' | head -1 || true)"
PUB=""
if [ -n "$ACCT" ]; then
  COMMENT="$(security find-generic-password -s https://sparkle-project.org 2>/dev/null \
    | grep '"icmt"' | sed 's/.*"icmt"<blob>=[^"]*"//; s/"[[:space:]]*$//' || true)"
  # The comment carries \012 escapes; %b turns them into real newlines.
  PUB="$(printf '%b' "$COMMENT" | tail -1 | tr -d '\r\n')"
fi
if ! printf '%s' "$PUB" | grep -qE '^[A-Za-z0-9+/=]{40,}$'; then
  if [ -z "$ACCT" ]; then ACCT="ed25519"; fi
  echo "==> Reading the Sparkle public key for account $ACCT (Keychain may ask once)"
  PUB="$("$GEN_KEYS" --account "$ACCT" -p 2>/dev/null \
    | sed -n 's|.*<string>\([A-Za-z0-9+/=]\{40,\}\)</string>.*|\1|p' | head -1)"
fi
printf '%s' "$PUB" | grep -qE '^[A-Za-z0-9+/=]{40,}$' \
  || { echo "FAILED: could not read a Sparkle EdDSA public key from the login keychain"; exit 1; }

FEED="https://github.com/$REPO/releases/latest/download/appcast.xml"
echo "==> Feed:  $FEED"
echo "==> Key:   $PUB"

# project.yml is the source of truth; xcodegen regenerates Info.plist from it.
sed -i '' -E 's|^( *SUFeedURL: *).*|\1"'"$FEED"'"|' "$ROOT/project.yml"
sed -i '' -E 's|^( *SUPublicEDKey: *).*|\1"'"$PUB"'"|' "$ROOT/project.yml"
grep -q "SUFeedURL: \"$FEED\"" "$ROOT/project.yml" \
  || { echo "FAILED: SUFeedURL not updated in project.yml"; exit 1; }
grep -q "SUPublicEDKey: \"$PUB\"" "$ROOT/project.yml" \
  || { echo "FAILED: SUPublicEDKey not updated in project.yml"; exit 1; }

if command -v xcodegen >/dev/null; then
  (cd "$ROOT" && xcodegen generate --quiet)
else
  echo "WARNING: xcodegen missing — Info.plist was not regenerated"
fi
PLIST="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$ROOT/Info.plist" 2>/dev/null || true)"
[ "$PLIST" = "$PUB" ] || { echo "FAILED: Info.plist still carries $PLIST — run xcodegen generate"; exit 1; }

cat > "$ROOT/update-channel.env" <<EOF
# Written by scripts/setup-update-channel.sh. release.sh sources this file.
RELEASE_REPO=$REPO
SPARKLE_KEY_ACCOUNT=$ACCT
SPARKLE_PUBLIC_ED_KEY=$PUB
EOF

if ! git -C "$ROOT" remote get-url fork >/dev/null 2>&1; then
  git -C "$ROOT" remote add fork "https://github.com/$REPO.git"
fi

git -C "$ROOT" add project.yml Info.plist update-channel.env
if ! git -C "$ROOT" diff --cached --quiet; then
  git -C "$ROOT" commit -m "Point the Sparkle channel at $REPO" >/dev/null
  echo "==> Committed channel config"
fi

echo
echo "Done. The app now trusts only updates signed with your Sparkle key."
echo "Publish the first build with:"
echo "  scripts/sync-upstream.sh --publish    # upstream tag + no-licensing patch"
echo "  # or, for the current tree:"
echo "  release.sh --local --repo $REPO"
