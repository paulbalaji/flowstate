#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p ../../.build
out=../../.build
zig=${ZIG:-$out/toolchain/bin/python-zig}
"$zig" build-obj -target aarch64-macos.14.0 -O ReleaseFast -lc --dep profiles -Mroot=stitch.zig -Mprofiles=../../Zig/camera_profiles.zig -femit-bin=$out/pano.o
clang -mmacosx-version-min=14.0 -fobjc-arc -O2 -framework Metal -framework Foundation dispatch.m "$out/pano.o" -o "$out/pano"
