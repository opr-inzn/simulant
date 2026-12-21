#!/bin/sh
# Usage: ./release.sh <version>, for example ./release.sh 0.1.1
# Tags the pushed HEAD as v<version>, builds and signs SImulant with Developer ID, notarizes and staples it,
# signs the zip with the update key and publishes it with appcast.xml as the latest GitHub release.
# Every copy of SImulant reads that appcast and installs the zip only if the update key's signature matches.
#
# Needs, once on the Mac that publishes:
#   - a "Developer ID Application" certificate in the keychain
#   - the update key: .build/artifacts/sparkle/Sparkle/bin/generate_keys --account simulant (back it up with -x; a lost key means no more updates)
#   - notarization credentials: xcrun notarytool store-credentials simulant-notary (or set SIMULANT_NOTARY_PROFILE)
#   - gh logged in with access to the repository
set -e
cd "$(dirname "$0")"
repo=opr-inzn/simulant
profile=${SIMULANT_NOTARY_PROFILE:-simulant-notary}
bin=.build/artifacts/sparkle/Sparkle/bin
fail() { echo "release.sh: $*" >&2; exit 1; }

version=$1
echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "give a version like 0.1.1"
tag=v$version

[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
gh auth status >/dev/null 2>&1 || fail "log in with gh auth login first"
git fetch -q --tags origin
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "$tag already exists"
git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1 && fail "$tag already exists on origin"
git merge-base --is-ancestor HEAD origin/main || fail "push HEAD to origin/main first"
security find-identity -v -p codesigning | grep -q "Developer ID Application" || fail "no Developer ID Application certificate"
xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1 || fail "no notarytool profile $profile (xcrun notarytool store-credentials $profile)"
swift package resolve
"$bin/generate_keys" --account simulant -p >/dev/null 2>&1 || fail "no update key in the keychain (generate_keys --account simulant, or -f to import a backup)"

previous=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
# The tag stays local until everything is built and signed, so a failed or stopped run leaves nothing behind.
work=$(mktemp -d)
pushed=0
cleanup() {
    rm -rf "$work"
    [ "$pushed" = 1 ] || git tag -d "$tag" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
git tag -a "$tag" -m "SImulant $version"

./build-app.sh --release
plist=build/SImulant.app/Contents/Info.plist
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = "$version" ] || fail "the build did not pick up $tag"
# An update signed with another key than the one in the app would be refused by every copy.
[ "$("$bin/generate_keys" --account simulant -p)" = "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$plist")" ] \
    || fail "the update key in the keychain does not match SUPublicEDKey in build-app.sh"

ditto -c -k --keepParent build/SImulant.app "$work/notarize.zip"
xcrun notarytool submit "$work/notarize.zip" --keychain-profile "$profile" --wait
xcrun stapler staple build/SImulant.app
spctl -a -vv build/SImulant.app

mkdir "$work/updates"
archive="$work/updates/SImulant-$version.zip"
ditto -c -k --sequesterRsrc --keepParent build/SImulant.app "$archive"

# Release notes: the commit subjects since the last release, for the update window and the GitHub release.
range=${previous:+$previous..}$tag
git log --format='%s' "$range" > "$work/subjects"
{
    echo "<ul>"
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's|.*|<li>&</li>|' "$work/subjects"
    echo "</ul>"
} > "$work/updates/SImulant-$version.html"
sed 's/^/- /' "$work/subjects" > "$work/notes.md"

"$bin/generate_appcast" --account simulant --embed-release-notes --maximum-versions 1 \
    --download-url-prefix "https://github.com/$repo/releases/download/$tag/" \
    --link "https://github.com/$repo" "$work/updates"
grep -q 'sparkle:edSignature' "$work/updates/appcast.xml" || fail "appcast.xml has no signature"

git push -q origin "$tag"
pushed=1
if ! gh release create "$tag" --repo "$repo" --verify-tag --title "SImulant $version" --notes-file "$work/notes.md" \
    "$archive" "$work/updates/appcast.xml"; then
    # Without a release the tag would block running this again.
    git push -q --delete origin "$tag" && pushed=0
    fail "gh release create failed, so $tag was removed again"
fi
echo "Released SImulant $version: https://github.com/$repo/releases/tag/$tag"
