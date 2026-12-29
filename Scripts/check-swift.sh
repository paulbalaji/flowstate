#!/bin/bash
# Type-check every Swift target with the compiler that CI uses, and show the errors of all of them.
# It is older than the one on a new Mac and refuses some expressions that compile here.
# It is only unpacked, once for all worktrees. Nothing is installed, and Xcode and the system stay as they are.
set -euo pipefail
cd "$(dirname "$0")/.."
xcode=26.3 version=6.2.4
grep -qx " *xcode=$xcode" .github/actions/toolchain/action.yml ||
    { echo "CI no longer uses Xcode $xcode. Name its Swift version in $0." >&2; exit 1; }

if [[ -n ${CI:-} ]]; then
    swiftc=$(xcrun --find swiftc) sdk=$(xcrun --sdk macosx --show-sdk-path)
else
    # An interface of macOS 27 can use what this compiler does not know yet.
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
    [[ -d $sdk ]] || { echo "Install the Command Line Tools with the SDK for macOS 26. Missing: $sdk" >&2; exit 1; }
    home="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/.build/swift-$version"
    swiftc="$home/usr/bin/swiftc"
    if [[ ! -x $swiftc ]]; then
        echo "Fetching Swift $version from swift.org, 1.7 GB, once" >&2
        mkdir -p "$(dirname "$home")"
        new=$(mktemp -d "$home.XXXXXX")
        trap 'rm -rf "$new"' EXIT
        curl -fL --progress-bar -o "$new/swift.pkg" \
            "https://download.swift.org/swift-$version-release/xcode/swift-$version-RELEASE/swift-$version-RELEASE-osx.pkg"
        pkgutil --check-signature "$new/swift.pkg" | grep -qF 'Developer ID Installer: Swift Open Source (V9AUD2URP3)' ||
            { echo "The download is not signed by Swift" >&2; exit 1; }
        pkgutil --expand "$new/swift.pkg" "$new/pkg"
        mkdir "$new/swift"
        tar -xf "$new/pkg/swift-$version-RELEASE-osx-package.pkg/Payload" -C "$new/swift" \
            --include './usr/bin/swiftc' --include './usr/bin/swift-frontend' --include './usr/bin/swift-driver' \
            --include './usr/lib/swift/host/*' --include './usr/lib/swift/macosx/*' --include './usr/lib/swift/shims/*' \
            --include './usr/lib/swift/clang' --include './usr/lib/clang/*'
        # Another worktree may have been first. Then this copy goes.
        [[ -d $home ]] || mv "$new/swift" "$home"
    fi
fi

out=.build/swift-check
rm -rf "$out/results"
mkdir -p "$out/results"
check() { # name, options, then what to do with its files
    local name=$1
    shift
    "$swiftc" -sdk "$sdk" -target arm64-apple-macosx14.0 -swift-version 6 -parse-as-library -enable-testing -package-name flowstate \
        -module-cache-path "$out/cache" -I "$out" -I Zig/include -module-name "$name" "$@" Sources/"$name"/*.swift
}
# What the other targets need to know of these two. An error inside a function does not get in the way.
for name in Grain Flowstate; do
    check "$name" -emit-module -emit-module-path "$out/$name.swiftmodule" -Xfrontend -experimental-skip-non-inlinable-function-bodies \
        > "$out/results/$name-module" 2>&1 ||
        { cat "$out/results/$name-module"; echo "FAIL $name, so nothing that uses it could be checked" >&2; exit 1; }
done
# One file at a time, as SwiftPM does. A whole target at once misses errors that CI reports.
failed=0
for folder in Sources/*/; do
    name=$(basename "$folder")
    [[ $name != WindowBench ]] || continue # needs the timing build, which CI does not make
    check "$name" -enable-batch-mode -j "$(sysctl -n hw.ncpu)" -typecheck -Xfrontend -warn-long-expression-type-checking=300 > "$out/results/$name" 2>&1 || {
        failed=1
        echo "FAIL $name"
        # Without the warnings, and each error once.
        awk '/^[^ ].*: (error|warning|note): /{show = /: error: / && !seen[$0]++} /^error: /{show = 1} show' "$out/results/$name"
    }
    grep -E ": warning: expression took [0-9]+ms to type-check" "$out/results/$name" || true
done
[[ $failed == 0 ]] && echo "PASS all Swift targets compile with Swift $version"
exit $failed
