#!/bin/bash
# Build, sign, notarize, staple and verify the distributable DMG. Never installs or launches the app.
#
#   SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE=APPLE_NOTARY Tools/release.sh
#   DRY_RUN=1 Tools/release.sh     # ad-hoc signed, not notarized; output is marked UNSIGNED-DRYRUN
#
# Requires a clean working tree, so the binary is always traceable to a commit.
set -euo pipefail
cd "$(dirname "$0")/.."
DRY_RUN="${DRY_RUN:-0}"
VERSION=$(sed -nE 's/^ *MARKETING_VERSION: "(.*)"/\1/p' project.yml)
BUNDLE_ID=com.followmyfriends.opt
ENTITLEMENTS=FollowMyFriends/FollowMyFriends.entitlements
die() { echo "error: $*" >&2; exit 1; }
MNT=""
cleanup() {
  [ -z "$MNT" ] || { hdiutil detach -quiet "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true; }
  # Drop build copies from LaunchServices so they cannot shadow an installed app with the same bundle ID.
  local lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  find "$PWD/build" -type d -name 'FollowMyFriendsOpt.app' -prune -exec "$lsregister" -u {} \; >/dev/null 2>&1 || true
}
trap cleanup EXIT

[ -n "$VERSION" ] || die "no MARKETING_VERSION in project.yml"
[ -z "$(git status --porcelain)" ] || die "working tree is not clean"
COMMIT=$(git rev-parse HEAD)

if [ "$DRY_RUN" = 1 ]; then
  SIGN_IDENTITY=-; TIMESTAMP=--timestamp=none; NAME="FollowMyFriends-v$VERSION-macOS-UNSIGNED-DRYRUN"
else
  : "${SIGN_IDENTITY:?set SIGN_IDENTITY to a Developer ID Application identity}"
  : "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile}"
  TIMESTAMP=--timestamp; NAME="FollowMyFriends-v$VERSION-macOS"
  security find-identity -v -p codesigning | grep -F "$SIGN_IDENTITY" | grep -q '"Developer ID Application: ' \
    || die "SIGN_IDENTITY is not a valid Developer ID Application identity"
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null || die "notary profile does not validate"
fi

OUT="build/release-$VERSION"; rm -rf "$OUT"; mkdir -p "$OUT"
echo "== archive $VERSION from $COMMIT"
xcodebuild archive -project FollowMyFriendsOpt.xcodeproj -scheme FollowMyFriends -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$OUT/app.xcarchive" \
  -derivedDataPath build/DerivedData-release -clonedSourcePackagesDirPath build/SourcePackages \
  -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO >"$OUT/build.log" 2>&1 \
  || { tail -40 "$OUT/build.log"; exit 1; }
STAGE="$OUT/dmg"; mkdir "$STAGE"
ditto "$OUT/app.xcarchive/Products/Applications/FollowMyFriendsOpt.app" "$STAGE/FollowMyFriendsOpt.app"
APP="$STAGE/FollowMyFriendsOpt.app"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
[ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] || die "unexpected bundle identifier"
[ "$(plist CFBundleShortVersionString)" = "$VERSION" ] || die "unexpected version"

echo "== sign"
# Nested code first (inside out), then the app. All dependencies are currently linked statically.
if [ -d "$APP/Contents/Frameworks" ]; then
  find "$APP/Contents/Frameworks" -depth \( -name '*.framework' -o -name '*.dylib' -o -name '*.xpc' \) -print0 |
    while IFS= read -r -d '' item; do codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" "$item"; done
fi
codesign --force --options runtime "$TIMESTAMP" --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

notarize() { # file
  local result="$OUT/notary-$(basename "$1").json" id status
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$result" || true
  id=$(plutil -extract id raw "$result") || die "notarization submission failed"
  status=$(plutil -extract status raw "$result") || status=unknown
  echo "notarization $(basename "$1"): id=$id status=$status"
  [ "$status" = Accepted ] || { xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true; die "not accepted"; }
}

if [ "$DRY_RUN" != 1 ]; then
  echo "== notarize and staple the app"
  ditto -c -k --keepParent "$APP" "$OUT/app.zip"
  notarize "$OUT/app.zip"
  xcrun stapler staple "$APP"
fi

echo "== disk image"
ln -s /Applications "$STAGE/Applications"
DMG="$OUT/$NAME.dmg"
hdiutil create -quiet -volname "FollowMyFriends $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
if [ "$DRY_RUN" != 1 ]; then
  codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi

echo "== verify the final image"
MNT=$(mktemp -d)
hdiutil verify -quiet "$DMG"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG"
[ "$(readlink "$MNT/Applications")" = /Applications ] || die "Applications shortcut missing"
codesign --verify --deep --strict "$MNT/FollowMyFriendsOpt.app"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MNT/FollowMyFriendsOpt.app/Contents/Info.plist")" = "$VERSION" ] \
  || die "version mismatch in the image"
if [ "$DRY_RUN" != 1 ]; then
  xcrun stapler validate "$MNT/FollowMyFriendsOpt.app"
  spctl --assess --type execute --verbose=2 "$MNT/FollowMyFriendsOpt.app"
fi
(cd "$OUT" && shasum -a 256 "$NAME.dmg" | tee "$NAME.dmg.sha256")
echo "commit: $COMMIT"
[ "$DRY_RUN" = 1 ] && echo "DRY RUN: ad-hoc signed and not notarized. Do not distribute."
exit 0
