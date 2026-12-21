#!/usr/bin/env bash
#
# Build a Developer ID–signed, notarized, stapled release of Plex Library Analytics.
#
#   scripts/release.sh                  # archive → export → notarize app → DMG → notarize DMG → verify
#   scripts/release.sh --skip-notarize  # sign + DMG + codesign checks only (no Apple submission)
#
# Environment overrides:
#   NOTARY_PROFILE   notarytool keychain profile   (default: notarytool-profile)
#   SIGN_IDENTITY    codesign identity for the DMG (default: SHA-1 of the keychain's
#                    "Developer ID Application" identity for team M3NJQ46ZD5)
#   OUTPUT_DIR       where build products go       (default: <repo>/build/release)
#
# One-time setup for notarization (app-specific password from appleid.apple.com):
#   xcrun notarytool store-credentials notarytool-profile \
#     --apple-id <apple-id> --team-id M3NJQ46ZD5 --password <app-specific-password>
#
set -euo pipefail

APP_NAME="Plex Library Analytics"
SCHEME="$APP_NAME"
TEAM_ID="M3NJQ46ZD5"
NOTARY_PROFILE="${NOTARY_PROFILE:-notarytool-profile}"
# Unless overridden, resolve the signing identity at runtime: the SHA-1 of the first valid
# "Developer ID Application" identity for $TEAM_ID in the keychain.
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning \
    | awk -v team="($TEAM_ID)\"" '!found && /"Developer ID Application: / && index($0, team) { print $2; found = 1 }' \
    || true)"
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$REPO_ROOT/build/release}"
PROJECT="$REPO_ROOT/$APP_NAME.xcodeproj"
EXPORT_OPTIONS="$REPO_ROOT/scripts/ExportOptions.plist"

ARCHIVE_PATH="$OUTPUT_DIR/$APP_NAME.xcarchive"
EXPORT_DIR="$OUTPUT_DIR/export"
APP_PATH="$EXPORT_DIR/$APP_NAME.app"
APP_ZIP="$OUTPUT_DIR/$APP_NAME.zip"
DMG_STAGING="$OUTPUT_DIR/dmg-staging"
DMG_PATH="$OUTPUT_DIR/$APP_NAME.dmg"   # GitHub renders this as "Plex.Library.Analytics.dmg"

SKIP_NOTARIZE=0
for arg in "$@"; do
  case "$arg" in
    --skip-notarize) SKIP_NOTARIZE=1 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Submit a file to the notary service, wait, and fail with the log unless Accepted.
notarize() {
  local file="$1" out id status
  out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" \
          --wait --output-format json)" || { echo "$out" >&2; fail "notarytool submit failed for $file"; }
  id="$(plutil -extract id raw -o - - <<<"$out")"
  status="$(plutil -extract status raw -o - - <<<"$out")"
  echo "Submission $id: $status"
  echo "$(basename "$file")	$id	$status" >>"$OUTPUT_DIR/notarization.txt"
  if [[ "$status" != "Accepted" ]]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    fail "Notarization of $(basename "$file") was $status"
  fi
}

# ---------------------------------------------------------------------------
step "Preflight"
[[ -n "$SIGN_IDENTITY" ]] \
  || fail "No Developer ID Application identity for team $TEAM_ID in keychain (set SIGN_IDENTITY to override)"
security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY" \
  || fail "Signing identity not found in keychain: $SIGN_IDENTITY"
echo "Identity: $SIGN_IDENTITY"
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null \
    || fail "notarytool profile '$NOTARY_PROFILE' is not usable (see header for setup, or pass --skip-notarize)"
  echo "Notary profile: $NOTARY_PROFILE"
else
  echo "Notarization: SKIPPED (--skip-notarize)"
fi

rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

# ---------------------------------------------------------------------------
step "Archive (Release)"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -archivePath "$ARCHIVE_PATH" \
  -quiet

step "Export (Developer ID)"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -exportPath "$EXPORT_DIR" \
  -quiet
[[ -d "$APP_PATH" ]] || fail "Export did not produce $APP_PATH"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Contents/Info.plist")"
echo "Version $VERSION ($BUILD)"

step "Check app signature"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
SIG_INFO="$(codesign -dvv "$APP_PATH" 2>&1)"
grep -q "^Authority=Developer ID Application" <<<"$SIG_INFO" || fail "App is not signed with Developer ID"
grep -q "^TeamIdentifier=$TEAM_ID" <<<"$SIG_INFO"             || fail "Unexpected team identifier"
grep -q "flags=.*runtime" <<<"$SIG_INFO"                      || fail "Hardened runtime is not enabled"
grep -q "^Timestamp=" <<<"$SIG_INFO"                          || fail "Signature has no secure timestamp"
if codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null | grep -q "get-task-allow"; then
  fail "Release build contains com.apple.security.get-task-allow"
fi
echo "Developer ID, team $TEAM_ID, hardened runtime, timestamped, no get-task-allow"

# ---------------------------------------------------------------------------
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  step "Notarize app"
  ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"
  notarize "$APP_ZIP"
  rm -f "$APP_ZIP"

  step "Staple app"
  xcrun stapler staple "$APP_PATH"
fi

# ---------------------------------------------------------------------------
step "Build DMG"
mkdir -p "$DMG_STAGING"
ditto "$APP_PATH" "$DMG_STAGING/$APP_NAME.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGING"

step "Sign DMG"
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
codesign --verify --strict --verbose=2 "$DMG_PATH"

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  step "Notarize DMG"
  notarize "$DMG_PATH"

  step "Staple DMG"
  xcrun stapler staple "$DMG_PATH"
fi

# ---------------------------------------------------------------------------
step "Verify"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --verify --strict --verbose=2 "$DMG_PATH"

MOUNT_POINT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_POINT" "$DMG_PATH" >/dev/null
trap 'hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 || true' EXIT
codesign --verify --deep --strict --verbose=2 "$MOUNT_POINT/$APP_NAME.app"

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  spctl -a -vvv -t exec "$APP_PATH"
  spctl -a -vvv -t exec "$MOUNT_POINT/$APP_NAME.app"
  spctl -a -vvv -t open --context context:primary-signature "$DMG_PATH"
  xcrun stapler validate "$APP_PATH"
  xcrun stapler validate "$MOUNT_POINT/$APP_NAME.app"
  xcrun stapler validate "$DMG_PATH"
else
  echo "(Gatekeeper/stapler checks skipped: not notarized. spctl output for reference:)"
  spctl -a -vvv -t exec "$APP_PATH" 2>&1 || true
fi

hdiutil detach "$MOUNT_POINT" >/dev/null
trap - EXIT

step "Done"
echo "App: $APP_PATH"
echo "DMG: $DMG_PATH"
echo "Version: $VERSION ($BUILD)"
shasum -a 256 "$DMG_PATH"
[[ -f "$OUTPUT_DIR/notarization.txt" ]] && { echo "Notarization submissions:"; cat "$OUTPUT_DIR/notarization.txt"; }
exit 0
