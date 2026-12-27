#!/bin/bash
# Build the private catalogue inventory probe separately from the app.
set -euo pipefail
cd "$(dirname "$0")/.."
zig=${ZIG:-.build/toolchain/bin/python-zig}
sdk=$(xcrun --show-sdk-path)
out=.build/classic-inventory
mkdir -p "$out"
cat > "$out/native.h" <<'HEADER'
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>
#include <copyfile.h>
#include <sqlite3.h>
#include <errno.h>
#include <stdio.h>
#include <zlib.h>
HEADER
"$zig" translate-c -lc -I "$sdk/usr/include" "$out/native.h" > "$out/native.zig"
"$zig" build-obj -O safe -lc --dep native -Mroot=Scripts/classic_inventory.zig \
    -Mnative="$out/native.zig" -femit-bin="$out/inventory.o"
xcrun clang -isysroot "$sdk" "$out/inventory.o" -lsqlite3 -lz -o "$out/inventory"
