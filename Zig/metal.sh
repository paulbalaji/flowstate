#!/bin/bash
# Build the preview and canvas together so host tools use the app's shaders.
set -euo pipefail
source_file=$1
native=$2
output=$3
dir=$(dirname "$output")
if [[ $# == 4 ]]; then
    xxd -i -n shader "$4" > "$dir/preview.h"
elif xcrun -f metal >/dev/null 2>&1; then
    xcrun metal -std=metal3.1 -mmacosx-version-min=14.0 -fno-fast-math -c "$source_file" -o "$dir/preview.air"
    xcrun metallib "$dir/preview.air" -o "$dir/preview.metallib"
    shasum -a 256 "$source_file" "$dir/preview.metallib" | cut -d " " -f 1 > "$dir/preview.sha256"
    xxd -i -n shader "$dir/preview.metallib" > "$dir/preview.h"
else
    # Command Line Tools has no offline compiler. Validate with the local
    # device compiler at build time and load the same source on the target.
    xxd -i -n shader "$source_file" > "$dir/preview.h"
    echo '#define METAL_SOURCE 1' >> "$dir/preview.h"
    xcrun clang -target arm64-apple-macos14 -fobjc-arc -I "$dir" -DCHECK_METAL "$native" -framework Metal -framework Foundation -o "$dir/check"
    "$dir/check"
fi
xcrun clang -target arm64-apple-macos14 -fobjc-arc -I "$dir" -O2 -c "$native" -o "$output"
