#!/bin/bash
# Publish a pushed tag: build the app from it, then create the GitHub release
# with the notes for that version in CHANGELOG.md and the app attached.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "flowstate: $*" >&2; exit 1; }
[[ $# == 1 && $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Usage: Scripts/release.sh v0.2.0"
version=${1#v}
if [[ -z ${ZIG:-} && -x .build/toolchain/bin/python-zig ]]; then
    export ZIG="$PWD/.build/toolchain/bin/python-zig"
fi
git fetch --quiet origin "refs/tags/$1:refs/tags/$1"
# A tag passes only when some run did every job for the same app code. Scripts/ci_jobs.py sees to that.
commit=$(git rev-parse "$1^{commit}")
run=$(gh run list --workflow checks.yml --event push --branch "$1" --commit "$commit" \
    --status success --json databaseId --jq '.[0].databaseId // empty')
[[ -n $run ]] || fail "CI has not passed on $1"

work=$(mktemp -d)
trap 'rm -R "$work"' EXIT
mkdir "$work/source" "$work/test"
git archive "$commit" | tar -x -C "$work/source"
build="$work/source/.build"
gh run download "$run" --name shaders --dir "$build" || fail "Missing Metal library for $1"
[[ $(cat "$build/preview.commit") == "$commit" ]] || fail "Metal library is from a different commit"
[[ -s $build/preview.metallib ]] || fail "Empty Metal library for $1"
hashes=$(cd "$work/source" && shasum -a 256 Zig/preview.metal .build/preview.metallib | cut -d " " -f 1)
[[ $(cat "$build/preview.sha256") == "$hashes" ]] || fail "preview.metal or its compiled library differs from CI"
awk -v heading="## [$version]" '
    index($0, heading) == 1 { found = 1; next }
    found && (/^## / || /^\[[^]]*\]: /) { exit }
    found { print }' "$work/source/CHANGELOG.md" > "$work/notes.md"
grep -q '^- ' "$work/notes.md" || fail "CHANGELOG.md has no notes for $version"
cat >> "$work/notes.md" <<NOTES
### Install

Download \`flowstate-$version.zip\`, open it and move flowstate to Applications. The app isn't notarised by Apple yet, so macOS blocks it the first time. [How to open it](https://github.com/paulbalaji/flowstate/blob/$1/README.md#install)
NOTES

"$work/source/Scripts/package.sh" app-checks -Dmetallib="$build/preview.metallib"
app="$work/source/.build/flowstate.app"
binary="$app/Contents/MacOS/flowstate"
[[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "$version" ]] ||
    fail "The app does not report version $version"
# Scan the entire executable, including the Mach-O symbol table.
if LC_ALL=C grep -aFq -e "$HOME" -e "$work" "$binary"; then
    fail "The app contains a local path"
else
    [[ $? == 1 ]] || fail "Could not check the app for local paths"
fi

zip="$work/flowstate-$version.zip"
ditto -c -k --keepParent "$app" "$zip"
ditto -x -k "$zip" "$work/test"
codesign --verify --strict "$work/test/flowstate.app"
"$work/source/.build/AppChecks" workspace "$work/test/flowstate.app"
"$work/source/.build/AppChecks" controls
(cd "$work" && shasum -a 256 "flowstate-$version.zip" > "flowstate-$version.zip.sha256")
gh release create "$1" --verify-tag --title "flowstate $version" --notes-file "$work/notes.md" \
    "$zip" "$zip.sha256"
cat "$zip.sha256"
