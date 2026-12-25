#!/bin/bash
# Release from this Mac, for when the GitHub Mac runners are stuck.
#
#   scripts/release.sh             test, build, sign and notarize; publishes nothing
#   scripts/release.sh --publish   the same, then create the GitHub release
#
# Run it on the pushed release branch and merge afterwards: the workflow on main then
# finds the release and skips. A finished build of the same commit is reused.
#
# Needs the Developer ID certificate and the Sparkle key in the keychain, and a login for
# Apple's notary service, stored once with:
#   xcrun notarytool store-credentials copier --apple-id <id> --team-id 337L47P9N7
# COPIER_NOTARY_PROFILE=<name> uses another stored login.
set -euo pipefail

REPO=yannickpulver/copier
TEAM=337L47P9N7
PROFILE="${COPIER_NOTARY_PROFILE:-copier}"
cd "$(dirname "$0")/.."
fail() { echo "error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

PUBLISH=false
case "${1:-}" in
  "") ;;
  --publish) PUBLISH=true ;;
  *) fail "unknown option $1" ;;
esac

VERSION=$(tr -d '[:space:]' < VERSION)
SHA=$(git rev-parse HEAD)
OUT="$PWD/macos/.build/release/$VERSION-${SHA:0:8}"
APP="$OUT/export/Copier.app"
ZIP="$OUT/Copier-$VERSION.zip"
APPCAST="$OUT/appcast.xml"

git diff --quiet HEAD || fail "there are uncommitted changes"
git fetch -q origin
[ -n "$(git branch -r --contains "$SHA")" ] || fail "push this commit first"
if gh release view "v$VERSION" --repo "$REPO" >/dev/null 2>&1; then
  fail "v$VERSION is already released, bump VERSION"
fi

if [ ! -f "$APPCAST" ]; then
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
    || fail "no working notary login \"$PROFILE\", see the top of this script"

  # Sparkle only offers higher build numbers, and CI uses its run number. The latest run's
  # number is above the last release and below every CI release to come.
  BUILD=$(gh run list --repo "$REPO" --workflow release.yml --limit 1 --json number --jq '.[0].number')
  LAST=$(curl -fsSL "https://github.com/$REPO/releases/latest/download/appcast.xml" \
    | sed -n 's:.*<sparkle\:version>\([0-9]*\)</sparkle\:version>.*:\1:p')
  [ "$BUILD" -gt "$LAST" ] || fail "build $BUILD is not above the released build $LAST"

  rm -rf "$OUT" && mkdir -p "$OUT"
  step "Test"
  (cd macos/CopierCore && swift test) > "$OUT/test.log" 2>&1 || fail "tests failed, see $OUT/test.log"

  step "Build $VERSION ($BUILD)"
  # Tuist caches the manifest and would miss a changed VERSION file, but not this variable.
  (cd macos && TUIST_COPIER_VERSION="$VERSION" tuist generate --no-open) > "$OUT/build.log" 2>&1 || fail "tuist failed, see $OUT/build.log"
  xcodebuild archive \
    -workspace macos/Copier.xcworkspace -scheme Copier -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath macos/.build/release/DerivedData \
    -archivePath "$OUT/Copier.xcarchive" \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    OTHER_CODE_SIGN_FLAGS=--timestamp DEVELOPMENT_TEAM="$TEAM" \
    CURRENT_PROJECT_VERSION="$BUILD" >> "$OUT/build.log" 2>&1 || fail "build failed, see $OUT/build.log"

  plutil -create xml1 "$OUT/ExportOptions.plist"
  plutil -insert method -string developer-id "$OUT/ExportOptions.plist"
  plutil -insert teamID -string "$TEAM" "$OUT/ExportOptions.plist"
  plutil -insert signingStyle -string manual "$OUT/ExportOptions.plist"
  xcodebuild -exportArchive -archivePath "$OUT/Copier.xcarchive" -exportPath "$OUT/export" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" >> "$OUT/build.log" 2>&1 || fail "export failed, see $OUT/build.log"

  BUILT=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
  BUILT="$BUILT ($(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist"))"
  [ "$BUILT" = "$VERSION ($BUILD)" ] || fail "built $BUILT instead of $VERSION ($BUILD)"

  step "Notarize"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
  xcrun stapler staple -q "$APP"
  rm "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  spctl -a -vv "$APP"
  codesign --verify --deep --strict "$APP"

  step "Sign the update"
  SIGN=$(find macos/.build/release/DerivedData/SourcePackages/artifacts -path '*/Sparkle/bin/sign_update' | head -n 1)
  # Prints `sparkle:edSignature="…" length="…"`, the attributes of <enclosure>.
  # It prints its errors there too, e.g. when the keychain prompt was cancelled.
  SIGNATURE=$("$SIGN" "$ZIP") || fail "sign_update: $SIGNATURE"
  # Same feed as in .github/workflows/release.yml. Written last: it marks a finished build.
  cat > "$APPCAST.tmp" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Copier</title>
    <item>
      <title>Copier ${VERSION}</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/${REPO}/releases/tag/v${VERSION}</sparkle:fullReleaseNotesLink>
      <enclosure url="https://github.com/${REPO}/releases/download/v${VERSION}/Copier-${VERSION}.zip" type="application/octet-stream" ${SIGNATURE} />
    </item>
  </channel>
</rss>
XML
  xmllint --noout "$APPCAST.tmp"
  mv "$APPCAST.tmp" "$APPCAST"
fi
echo "Ready: $ZIP"

if $PUBLISH; then
  step "Publish v$VERSION"
  # The branch is not merged yet, so the generated notes would miss its pull request.
  NOTES=$(gh pr view --json title,url --jq '"* \(.title): \(.url)"' 2>/dev/null || true)
  gh release create "v$VERSION" "$ZIP" "$APPCAST" --repo "$REPO" --target "$SHA" \
    --title "Copier $VERSION" --notes "$NOTES" --generate-notes
  echo "Now merge the branch. The published release updates the Homebrew tap."
else
  echo "Nothing was published. Add --publish for that."
fi
