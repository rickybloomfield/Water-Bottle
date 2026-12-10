#!/usr/bin/env bash
#
# Archive Hydration (the app, the widget, the watch app and the complication),
# upload it to App Store Connect, and put it on TestFlight.
#
#   tools/release/release.sh                       # next build number, internal testers
#   tools/release/release.sh --notes "What changed"
#   tools/release/release.sh --build 12            # a build number of your choosing
#   tools/release/release.sh --archive-only        # stop after archiving
#   tools/release/release.sh --skip-upload         # archive and export, upload nothing
#   tools/release/release.sh --skip-archive        # reuse the newest archive
#   tools/release/release.sh --validate-only       # dry run through Apple's validation
#   tools/release/release.sh --group "Name"        # a group other than TestFlight Internal
#
# Archives land in ~/Library/Developer/Xcode/Archives/<date>/, so they show up in
# Xcode's Organizer like a Product > Archive run.
#
# Xcode must be signed in with the Apple ID that owns the team: signing uses the
# cloud-managed distribution certificate, which an API key can't see. The API
# key (tools/release/asc.env, gitignored) uploads and talks to TestFlight.
# See README.md.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT="$ROOT/App/HidrateTestApp.xcodeproj"
SCHEME="HidrateTestApp"
BUNDLE_ID="com.rickybloomfield.HidrateTestApp"
TEAM_ID="R26GJ8D22R"
GROUP="TestFlight Internal"
ARCHIVE_ROOT="$HOME/Library/Developer/Xcode/Archives"
ASC="$ROOT/tools/release/asc.py"

DO_ARCHIVE=1
DO_EXPORT=1
DO_UPLOAD=1
DO_TESTFLIGHT=1
VALIDATE_ONLY=0
NOTES=""
BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive-only)    DO_EXPORT=0; DO_UPLOAD=0; DO_TESTFLIGHT=0; shift ;;
    --skip-upload)     DO_UPLOAD=0; DO_TESTFLIGHT=0; shift ;;
    --skip-archive)    DO_ARCHIVE=0; shift ;;
    --skip-testflight) DO_TESTFLIGHT=0; shift ;;
    --validate-only)   VALIDATE_ONLY=1; DO_TESTFLIGHT=0; shift ;;
    --group)           GROUP="$2"; shift 2 ;;
    --notes)           NOTES="$2"; shift 2 ;;
    --build)           BUILD="$2"; shift 2 ;;
    -h|--help)         sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# TestFlight refuses notes over 4000 characters, and only after the upload.
if [[ ${#NOTES} -gt 4000 ]]; then
  echo "The notes are ${#NOTES} characters; TestFlight takes 4000 at most." >&2
  exit 2
fi

# --- credentials ---------------------------------------------------------

ENV_FILE="$ROOT/tools/release/asc.env"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
fi

HAVE_KEY=0
if [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_KEY_PATH:-}" ]]; then
  ASC_KEY_PATH="${ASC_KEY_PATH/#\~/$HOME}"
  [[ "$ASC_KEY_PATH" == /* ]] || ASC_KEY_PATH="$ROOT/$ASC_KEY_PATH"
  export ASC_KEY_PATH
  [[ -f "$ASC_KEY_PATH" ]] && HAVE_KEY=1
fi
if [[ $DO_UPLOAD -eq 1 && $HAVE_KEY -eq 0 ]]; then
  echo "Set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH in tools/release/asc.env (see README.md)." >&2
  exit 1
fi

# The API key is deliberately not passed to xcodebuild: it gets a 403 on the
# cloud-managed distribution certificate, and xcodebuild then fails with "No
# signing certificate iOS Distribution found". xcodebuild signs through the
# Xcode account, as the Organizer does.

# --- helpers -------------------------------------------------------------

build_setting() {
  xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -showBuildSettings 2>/dev/null | awk -v k="$1" '$1 == k { print $3; exit }'
}

newest_archive() {
  find "$ARCHIVE_ROOT" -maxdepth 2 -name "$SCHEME [0-9]*.xcarchive" -print0 2>/dev/null \
    | xargs -0 ls -dt 2>/dev/null | head -1
}

SCRATCH_DIRS=()
cleanup_scratch() {
  for d in ${SCRATCH_DIRS[@]+"${SCRATCH_DIRS[@]}"}; do rm -rf "$d"; done
}
trap cleanup_scratch EXIT

# --- archive -------------------------------------------------------------

# The project is generated and git ignores it, so it may be missing or stale.
[[ $DO_ARCHIVE -eq 1 ]] && (cd "$ROOT/App" && xcodegen generate --quiet)

version="$(build_setting MARKETING_VERSION)"

if [[ $DO_ARCHIVE -eq 1 ]]; then
  # App Store Connect refuses a build number it has seen, so each release takes
  # the next one. It's passed to xcodebuild rather than written to the project,
  # so a release leaves nothing to commit.
  if [[ -z "$BUILD" ]]; then
    if [[ $HAVE_KEY -eq 1 ]] && next="$(python3 "$ASC" next-build --bundle-id "$BUNDLE_ID" 2>/dev/null)"; then
      BUILD="$next"
    else
      BUILD="$(build_setting CURRENT_PROJECT_VERSION)"
      echo "Couldn't ask App Store Connect for the next build number; using the project's ($BUILD)."
    fi
  fi
  echo "Hydration $version (build $BUILD)"

  if [[ $VALIDATE_ONLY -eq 1 ]]; then
    # A dry run shouldn't leave an entry in Xcode's Organizer.
    archive="$(mktemp -d)/$SCHEME.xcarchive"
    SCRATCH_DIRS+=("$(dirname "$archive")")
  else
    day="$(date +%Y-%m-%d)"
    stamp="$(date '+%-m-%-d-%y, %-I.%M %p')"
    archive="$ARCHIVE_ROOT/$day/$SCHEME $stamp.xcarchive"
    mkdir -p "$ARCHIVE_ROOT/$day"
  fi
  echo "Archiving to $archive"

  xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$archive" \
    -allowProvisioningUpdates \
    CURRENT_PROJECT_VERSION="$BUILD"
else
  archive="$(newest_archive)"
  [[ -n "$archive" ]] || { echo "no existing archive for $SCHEME" >&2; exit 1; }
  BUILD="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$archive/Info.plist")"
  echo "Reusing archive $archive (build $BUILD)"
fi

if [[ $DO_EXPORT -eq 0 ]]; then
  echo "Archived. Skipping export and upload."
  exit 0
fi

# --- export --------------------------------------------------------------

work="$(mktemp -d)"
SCRATCH_DIRS+=("$work")
cat > "$work/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>            <string>app-store-connect</string>
    <key>destination</key>       <string>export</string>
    <key>teamID</key>            <string>$TEAM_ID</string>
    <key>signingStyle</key>      <string>automatic</string>
    <key>uploadSymbols</key>     <true/>
    <key>manageAppVersionAndBuildNumber</key> <false/>
</dict>
</plist>
PLIST

echo "Exporting signed .ipa…"
xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportOptionsPlist "$work/ExportOptions.plist" \
  -exportPath "$work/export" \
  -allowProvisioningUpdates

ipa="$(ls "$work/export"/*.ipa 2>/dev/null | head -1)"
[[ -n "$ipa" ]] || { echo "export produced no .ipa" >&2; exit 1; }
echo "Exported $(du -h "$ipa" | cut -f1) → $(basename "$ipa")"

if [[ $DO_UPLOAD -eq 0 ]]; then
  echo "Skipping upload."
  exit 0
fi

# --- upload --------------------------------------------------------------

altool_action="--upload-app"
[[ $VALIDATE_ONLY -eq 1 ]] && altool_action="--validate-app"
echo "Running altool ${altool_action}…"
API_PRIVATE_KEYS_DIR="$(dirname "$ASC_KEY_PATH")" xcrun altool "$altool_action" \
  -f "$ipa" \
  -t ios \
  --apiKey "$ASC_KEY_ID" \
  --apiIssuer "$ASC_ISSUER_ID"

if [[ $VALIDATE_ONLY -eq 1 ]]; then
  echo "Validation only — nothing uploaded."
  exit 0
fi
echo "Upload accepted."

# --- TestFlight ----------------------------------------------------------

if [[ $DO_TESTFLIGHT -eq 0 ]]; then
  echo "Skipping TestFlight."
  exit 0
fi

echo "Waiting for build $BUILD to process, for \"$GROUP\"…"
args=(--bundle-id "$BUNDLE_ID" --platform IOS --build-number "$BUILD" --group "$GROUP")
[[ -n "$NOTES" ]] && args+=(--whats-new "$NOTES")
python3 "$ASC" distribute "${args[@]}"

echo
echo "Done: Hydration $version (build $BUILD) is on TestFlight."
