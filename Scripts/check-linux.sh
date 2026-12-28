#!/bin/bash
# Compile and link what CI's portable and tools jobs build on Linux. Run before pushing.
# The Swift targets follow, with the compiler of CI's Macs. Not covered: running the tests on Linux.
set -euo pipefail
cd "$(dirname "$0")/.."
zig=${ZIG:-.build/toolchain/bin/python-zig}
target=aarch64-linux-gnu.2.39 # Ubuntu 24.04 on Arm
out=.build/linux
mkdir -p $out/lib

# Zig includes glibc but not zlib. An empty function for each name in the macOS SDK is enough to link.
if [[ ! -f $out/lib/libz.so ]]; then
    grep -oE '\b_[a-z]\w*' "$(xcrun --show-sdk-path)/usr/lib/libz.tbd" | sort -u |
        sed 's/^_\(.*\)/void \1(void) {}/' > $out/zlib.c
    "$zig" cc -target $target -shared -fno-builtin -w -o $out/lib/libz.so $out/zlib.c
fi

# The workflow gives the portable commands and the Python tools name their libraries.
{
    grep -o 'python-zig fmt .*' .github/workflows/checks.yml | cut -d ' ' -f 2-
    grep -o 'python-zig test .*' .github/workflows/checks.yml | cut -d ' ' -f 2- |
        sed "s|$| -target $target -L$out/lib --test-no-exec --cache-dir .zig-cache|"
    grep -ohE '(load|_library)\("\w+\.zig"\)' Scripts/*.py | cut -d '"' -f 2 | sort -u |
        sed "s|\(.*\)\.zig|build --build-file Zig/build.zig -Dkernel=\1 -Dtarget=$target --search-prefix $out --prefix $out --cache-dir .zig-cache|"
} | xargs -P 5 -L 1 "$zig"
Scripts/check-swift.sh
