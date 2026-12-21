#!/bin/sh
# Usage: ./release.sh <version>, for example ./release.sh 0.2
# Tags the pushed HEAD as v<version>, builds and signs Awake with Developer ID, notarizes and staples it,
# signs the zip with the update key and publishes it with appcast.xml as the latest GitHub release.
# Every copy of Awake reads that appcast and installs the zip only if the update key's signature matches.
#
# Needs, once on the Mac that publishes:
#   - a "Developer ID Application" certificate in the keychain
#   - the update key: .build/artifacts/sparkle/Sparkle/bin/generate_keys --account awake (back it up with -x; a lost key means no more updates)
#   - notarization credentials: xcrun notarytool store-credentials awake-notary (or set AWAKE_NOTARY_PROFILE)
#   - gh logged in with access to the repository
set -e
cd "$(dirname "$0")"
repo=opr-inzn/awake
profile=${AWAKE_NOTARY_PROFILE:-awake-notary}
bin=.build/artifacts/sparkle/Sparkle/bin
fail() { echo "release.sh: $*" >&2; exit 1; }

version=$1
case "$version" in ""|*[!0-9.]*) fail "give a version like 0.2";; esac
tag=v$version

[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "$tag already exists"
git fetch -q origin
git merge-base --is-ancestor HEAD origin/main || fail "push HEAD to origin/main first"
security find-identity -v -p codesigning | grep -q "Developer ID Application" || fail "no Developer ID Application certificate"
xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1 || fail "no notarytool profile $profile (xcrun notarytool store-credentials $profile)"
swift package resolve
"$bin/generate_keys" --account awake -p >/dev/null 2>&1 || fail "no update key in the keychain (generate_keys --account awake, or -f to import a backup)"

previous=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
# The tag stays local until everything is built and signed, so a failed run leaves nothing behind.
git tag -a "$tag" -m "Awake $version"
trap 'git tag -d "$tag" >/dev/null 2>&1' EXIT

./build-app.sh --release
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' build/Awake.app/Contents/Info.plist)" = "$version" ] || fail "the build did not pick up $tag"

work=$(mktemp -d)
ditto -c -k --keepParent build/Awake.app "$work/notarize.zip"
xcrun notarytool submit "$work/notarize.zip" --keychain-profile "$profile" --wait
xcrun stapler staple build/Awake.app
spctl -a -vv build/Awake.app

mkdir "$work/updates"
archive="$work/updates/Awake-$version.zip"
ditto -c -k --sequesterRsrc --keepParent build/Awake.app "$archive"

# Release notes: the commit subjects since the last release, for the update window and the GitHub release.
range=${previous:+$previous..}$tag
git log --format='%s' "$range" > "$work/subjects"
{
    echo "<ul>"
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's|.*|<li>&</li>|' "$work/subjects"
    echo "</ul>"
} > "$work/updates/Awake-$version.html"
sed 's/^/- /' "$work/subjects" > "$work/notes.md"

"$bin/generate_appcast" --account awake --embed-release-notes --maximum-versions 1 \
    --download-url-prefix "https://github.com/$repo/releases/download/$tag/" \
    --link "https://github.com/$repo" "$work/updates"
grep -q 'sparkle:edSignature' "$work/updates/appcast.xml" || fail "appcast.xml has no signature"

git push origin "$tag"
trap - EXIT
gh release create "$tag" --repo "$repo" --verify-tag --title "Awake $version" --notes-file "$work/notes.md" \
    "$archive" "$work/updates/appcast.xml"
echo "Released Awake $version: https://github.com/$repo/releases/tag/$tag"
