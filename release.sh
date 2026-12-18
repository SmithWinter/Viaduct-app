#!/bin/bash
# Build a DISTRIBUTABLE Viaduct.app + notarized Viaduct.dmg for public download.
#
# Unlike build.sh (Apple Development, this-Mac-only), this signs with the
# Developer ID Application cert + hardened runtime + secure timestamp, then
# notarizes and staples the DMG so it opens cleanly on any Mac (no Gatekeeper
# warning). Requires: `xcrun notarytool store-credentials viaduct-notary ...`
# has been run once (stores Apple ID + team + app-specific password in keychain).
#
# It also produces the Sparkle update channel: a zip of the stapled .app plus a
# signed appcast.xml. Both get attached to the GitHub release alongside the DMG
# (the app's feed URL is .../releases/latest/download/appcast.xml). Signing the
# appcast needs the Sparkle EdDSA private key in the login keychain — see
# `bin/generate_keys` in the resolved Sparkle package.
#
# Usage: ./release.sh                      # build, sign, dmg, notarize, staple, appcast
#        ./release.sh --no-notarize        # stop after building the signed dmg
#        ./release.sh --local [--repo o/n] # own Sparkle channel: Apple Development
#                                           # signing, no notarization, still zip+appcast
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
REL="$ROOT/build/Build/Products/Release"
# Sign in /tmp, NOT in the repo: the repo is iCloud-synced and sync restamps
# com.apple.FinderInfo mid-sign, which codesign rejects ("detritus not allowed").
# /tmp is not synced, so signing is a clean one-shot — no detritus race.
WORK="/private/tmp/viaduct-release"
APP="$WORK/Viaduct.app"
APPEX="$APP/Contents/PlugIns/ViaductExtension.appex"
EXT_ENT="$ROOT/Extension/ViaductExtension.entitlements"
APP_ENT="$ROOT/Viaduct.entitlements"
KEYCHAIN_PROFILE="viaduct-notary"
NOTARIZE=1
LOCAL=0
# GitHub repo that hosts the Sparkle feed. Override per run with --repo, or
# persist it in update-channel.env (written by scripts/setup-update-channel.sh).
RELEASE_REPO="Wodiom/Viaduct-app"
SPARKLE_KEY_ACCOUNT=""
SPARKLE_ED_KEY_FILE=""
[ -f "$(cd "$(dirname "$0")" && pwd)/update-channel.env" ] && . "$(cd "$(dirname "$0")" && pwd)/update-channel.env"

while [ $# -gt 0 ]; do
  case "$1" in
    --no-notarize) NOTARIZE=0; shift ;;
    --local)       LOCAL=1; NOTARIZE=0; shift ;;
    --repo)        RELEASE_REPO="${2:?--repo needs owner/name}"; shift 2 ;;
    *)             echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# Developer ID Application identity — the one distributable outside the App Store.
# --local signs with Apple Development instead: the Sparkle channel still works
# because Sparkle accepts a valid EdDSA signature even when the code-signing
# identity differs (SUUpdateValidator: "Either DSA must be valid, or Apple Code
# Signing must be valid"). No notarization, so the DMG is for this Mac only.
if [ "$LOCAL" = 1 ]; then
  SIGN_ID="$(security find-identity -v -p codesigning | grep 'Apple Development' | head -1 | grep -oE '[A-F0-9]{40}')"
  [ -n "$SIGN_ID" ] || { echo "FAILED: no Apple Development identity found"; exit 1; }
  TS="--timestamp=none"
else
  SIGN_ID="$(security find-identity -v -p codesigning | grep 'Developer ID Application' | head -1 | grep -oE '[A-F0-9]{40}')"
  [ -n "$SIGN_ID" ] || { echo "FAILED: no Developer ID Application identity found (use --local for an Apple Development build)"; exit 1; }
  TS="--timestamp"
fi
echo "==> Signing identity: $SIGN_ID"

# Regenerate the Xcode project from project.yml. The pbxproj is generated, not
# hand-kept, so a bumped MARKETING_VERSION only reaches the build through
# xcodegen. Skipping this ships the previous version's Info.plist under a new
# tag, and since Sparkle compares CFBundleVersion, every installed copy then
# sees no update at all.
if command -v xcodegen >/dev/null; then
  echo "==> Generating Xcode project from project.yml"
  (cd "$ROOT" && xcodegen generate --quiet)
else
  echo "WARNING: xcodegen not installed; building whatever version the checked-in project carries"
fi

echo "==> Building (unsigned, universal)"
rm -rf "$REL"
# generic/platform=macOS is load-bearing: without it xcodebuild resolves the run
# destination to "My Mac", which pins ARCHS to this machine's arch and quietly
# ships an arm64-only app. The generic destination honours ARCHS (arm64 x86_64).
xcodebuild -project "$ROOT/Viaduct.xcodeproj" -scheme Viaduct \
  -configuration Release -derivedDataPath "$ROOT/build" \
  -destination 'generic/platform=macOS' \
  CODE_SIGNING_ALLOWED=NO >/dev/null

# An empty Polar value ships an app that can't sell licenses or check keys.
# A --no-notarize build never ships, so there it only warns.
MISSING_POLAR=()
for key in PolarOrganizationID PolarBenefitFirefox PolarBenefitSafari PolarBenefitMixed \
           PolarCheckoutSafari PolarPortalURL; do
  value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$REL/Viaduct.app/Contents/Info.plist" 2>/dev/null || true)"
  # PolarConfig trims, so a value of only whitespace counts as empty there too.
  [ -n "${value//[[:space:]]/}" ] || MISSING_POLAR+=("$key")
done
if [ ${#MISSING_POLAR[@]} -gt 0 ]; then
  if [ "$NOTARIZE" = 1 ]; then
    for key in "${MISSING_POLAR[@]}"; do
      echo "FAILED: $key is empty. Fill in the Polar values in project.yml."
    done
    exit 1
  fi
  echo "WARNING: empty Polar values: ${MISSING_POLAR[*]}. This build can't sell licenses or check keys."
fi

# Copy out of the iCloud-synced repo to /tmp, then sign there (see WORK note above).
echo "==> Staging to $WORK for signing"
rm -rf "$WORK" && mkdir -p "$WORK"
ditto "$REL/Viaduct.app" "$APP"

# Sign inside-out (Sparkle's helpers, then the framework, then the extension,
# then the app). --timestamp (secure, not =none) and
# --options runtime are MANDATORY for notarization. Nothing deep-signs for us
# here, so every nested executable inside Sparkle.framework has to be named
# explicitly — an unsigned one fails notarization for the whole app.
echo "==> Signing with Developer ID"
xattr -cr "$APP"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE" ]; then
  for item in "$SPARKLE/Versions/B/XPCServices/"*.xpc \
              "$SPARKLE/Versions/B/Updater.app" \
              "$SPARKLE/Versions/B/Autoupdate"; do
    [ -e "$item" ] || continue   # XPC services only ship in the sandboxed variant
    codesign --force --sign "$SIGN_ID" "$TS" --options runtime "$item"
  done
  codesign --force --sign "$SIGN_ID" "$TS" --options runtime "$SPARKLE"
fi
codesign --force --sign "$SIGN_ID" "$TS" --options runtime \
  --entitlements "$EXT_ENT" "$APPEX"
codesign --force --sign "$SIGN_ID" "$TS" --options runtime \
  --entitlements "$APP_ENT" "$APP"

# Gatekeeper assessment before we even notarize — catches signing mistakes early.
echo "==> Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Building DMG"
"$ROOT/dmg/make-dmg.sh" "$APP"
OUT="$ROOT/Viaduct.dmg"

# Delete the loose unsigned build product: a duplicate bundle with the installed
# app's bundle id can steal the Safari extension binding from /Applications and
# wedge the store-page progress card. $WORK survives a little longer — the
# Sparkle zip is cut from it once the app carries its notarization ticket.
rm -rf "$REL/Viaduct.app"

if [ "$NOTARIZE" = 0 ] && [ "$LOCAL" = 0 ]; then
  rm -rf "$WORK"
  echo "==> Done (unnotarized): $OUT"
  echo "    Users WILL hit Gatekeeper warnings. Re-run without --no-notarize to ship."
  echo "    No update zip or appcast — those only make sense for a shippable build."
  exit 0
fi

if [ "$NOTARIZE" = 1 ]; then
  # Notarize the DMG itself (staple works on the .dmg; users mount and drag).
  echo "==> Notarizing (submits to Apple, waits for result — can take a few min)"
  xcrun notarytool submit "$OUT" --keychain-profile "$KEYCHAIN_PROFILE" --wait

  echo "==> Stapling ticket"
  xcrun stapler staple "$OUT"
  xcrun stapler validate "$OUT"
  # The notarization ticket covers every code item in the submission, so the app
  # inside the DMG can be stapled directly from here. Sparkle installs the .app
  # out of a zip with no DMG involved, so it needs its own stapled ticket to
  # launch on a Mac that happens to be offline.
  xcrun stapler staple "$APP"
else
  echo "==> Skipping notarization (--local): Gatekeeper will warn on other Macs"
fi

# --- Sparkle update channel: zip of the stapled app + a signed appcast ---
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
# The number that actually shipped, against the one project.yml asked for. A
# mismatch means the build used a stale project and the release would carry the
# wrong version in its Info.plist, its zip name and its appcast.
WANT="$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' "$ROOT/project.yml" | head -1)"
[ "$VERSION" = "$WANT" ] || {
  echo "FAILED: built $VERSION but project.yml says $WANT — run 'xcodegen generate' and rebuild"
  exit 1
}
DIST="$ROOT/dist"
ZIP="$DIST/Viaduct-$VERSION.zip"
echo "==> Packaging update zip ($VERSION)"
rm -rf "$DIST" && mkdir -p "$DIST"
ditto -c -k --keepParent "$APP" "$ZIP"
rm -rf "$WORK"

# generate_appcast lives in the resolved Sparkle package. It reads the zip,
# signs it with the EdDSA private key from the login keychain, and writes the
# feed. Only this release's zip is in $DIST, so the feed carries a single item —
# all Sparkle needs to offer the update (deltas would need the back catalogue).
GEN="$ROOT/build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
if [ ! -x "$GEN" ]; then
  xcodebuild -project "$ROOT/Viaduct.xcodeproj" -scheme Viaduct \
    -derivedDataPath "$ROOT/build" -resolvePackageDependencies >/dev/null
fi
[ -x "$GEN" ] || { echo "FAILED: generate_appcast not found at $GEN"; exit 1; }

echo "==> Generating signed appcast"
PREFIX="https://github.com/$RELEASE_REPO/releases/download/v$VERSION/"
ED_KEY_ARGS=()
if [ -n "$SPARKLE_ED_KEY_FILE" ]; then
  ED_KEY_ARGS=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
else
  # Sparkle stores its EdDSA key as a generic password under service
  # https://sparkle-project.org. Older releases used the user name as the
  # account; generate_appcast defaults to "ed25519", so pass the real one.
  ACCT="${SPARKLE_KEY_ACCOUNT:-$(security find-generic-password -s https://sparkle-project.org 2>/dev/null | sed -n 's/.*"acct"<blob>="\(.*\)"/\1/p' | head -1)}"
  ED_KEY_ARGS=(--account "${ACCT:-ed25519}")
fi
"$GEN" "$DIST" -o "$DIST/appcast.xml" \
  --download-url-prefix "$PREFIX" "${ED_KEY_ARGS[@]}"

echo "==> Done: $OUT (signed + notarized + stapled — ships clean on any Mac)"
echo
echo "Publish — the tag MUST be v$VERSION or the appcast's download URLs 404:"
echo "  gh release create v$VERSION \\"
echo "    \"$OUT\" \"$ZIP\" \"$DIST/appcast.xml\" \\"
echo "    --title \"Viaduct $VERSION\" --notes \"...\""
