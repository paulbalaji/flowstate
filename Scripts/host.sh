#!/bin/bash
# Called by build.zig with the actual output object from its dependency graph.
set -euo pipefail
cd "$(dirname "$0")/.."
action=$1
build=(swift build -c release)
# CI optimises file by file, on every core. A whole module takes more than twice as long, on one core for most of it.
# What people download is one module, which release.sh checks.
# With its own driver, SwiftPM compiles a program beside the library it uses, and not only once all of that is optimised.
[[ -z ${CI:-} ]] || build+=(-Xswiftc -no-whole-module-optimization --use-integrated-swift-driver)
unset FLOWSTATE_TIMING
if [[ $action == timing ]]; then
    # The hooks need a compile flag. Keep these objects away from the app's.
    export FLOWSTATE_TIMING=1
    build+=(--scratch-path .build/timing)
fi
# SwiftPM stops at the first target that does not compile. One run of CI shows the errors of all of them.
swiftFailed() { [[ -z ${CI:-} ]] || Scripts/check-swift.sh >&2 || true; exit 1; }
# Zig shows the output of a step only when it ends, so each says how long it took and how much processing that was.
timed() { local TIMEFORMAT="Building $1 took %R s with %U s of processing"; time "${@:2}" >&2; }
# For CI's three cores the library alone is too little work. There it comes with the checks, in one build.
[[ $action != library || -z ${CI:-} ]] || exit 0
if [[ $action == library ]]; then timed "$3" "${build[@]}" "${@:2}" || swiftFailed; exit; fi
if [[ $action == icon ]]; then
    xcrun swift Scripts/icon.swift .build/flowstate.iconset
    exec iconutil --convert icns .build/flowstate.iconset --output .build/flowstate.icns
fi
engine=$2
preview=$3
shift 3
bin=$("${build[@]}" --show-bin-path)
compile() {
    timed "$1" "${build[@]}" --product "$@" -Xlinker "$engine" -Xlinker "$preview" -Xlinker -framework -Xlinker Metal -Xlinker -lxml2 -Xlinker -lz || swiftFailed
}
# SwiftPM says it was built for macOS 14, and macOS treats an app by the SDK it names. Say the same as the app.
appChecks() { compile AppChecks -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$(xcrun --sdk macosx --show-sdk-version)"; }
tool() {
    local name=$1
    shift
    compile "$name"
    "$bin/$name" "$@"
}

case "$action" in
    test-host)
        # CI runs the halves of Checks on two Macs. The first has the kernels, too.
        [[ ${FLOWSTATE_PART:-0/2} != 0/2 ]] || tool KernelBench --check-only
        # Says how busy the Mac was, too.
        time tool Checks "$@"
        exit ;;
    checks)
        compile Checks
        [[ ${FLOWSTATE_PART:-0/2} != 0/2 ]] || compile KernelBench
        exit ;;
    app-checks)
        appChecks
        cp "$bin/AppChecks" Resources/wordmark.svg Resources/howe-ridge.jpg .build/
        builtFor() { xcrun vtool -show-build "$1" | grep -E "platform|minos|sdk"; }
        [[ $(builtFor .build/AppChecks) == "$(builtFor .build/flowstate.app/Contents/MacOS/flowstate)" ]] ||
            { echo "AppChecks and the app name different versions of macOS" >&2; exit 1; }
        shasum -a 256 .build/flowstate.app/Contents/MacOS/flowstate | cut -d ' ' -f 1 > .build/AppChecks.app-sha256
        exit ;;
    tools)
        compile RenderPairs
        compile Screenshots
        cp "$bin/RenderPairs" "$bin/Screenshots" .build/
        exit ;;
    screenshots)
        compile Screenshots
        cp Resources/wordmark.svg "$bin/"
        "$bin/Screenshots" "$@"
        exit ;;
    render) tool RenderPairs "$@"; exit ;;
    bench) tool KernelBench "$@"; exit ;;
    workflow) tool WorkflowBench "$@"; exit ;;
    timing) tool WindowBench "$@"; exit ;;
    app)
        if [[ -n ${CI:-} ]]; then
            appChecks
            timed FlowstateMac "${build[@]}" --product FlowstateMac
        fi ;;
    *) exit 2 ;;
esac

app=.build/flowstate.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/wordmark.svg Resources/howe-ridge.jpg "$app/Contents/Resources/"
cp .build/flowstate.icns "$app/Contents/Resources/flowstate.icns"
xcrun swiftc -target arm64-apple-macosx14.0 "$1" "$bin/libFlowstateMac.a" "$engine" "$preview" \
    -Xlinker -dead_strip -Xlinker -S -lsqlite3 -lxml2 -lz -framework Metal -framework AppKit \
    -o "$app/Contents/MacOS/flowstate"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.paulbalaji.flowstate</string>
  <key>CFBundleName</key><string>flowstate</string>
  <key>CFBundleExecutable</key><string>flowstate</string>
  <key>CFBundleIconFile</key><string>flowstate.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>UTExportedTypeDeclarations</key>
  <array><dict>
    <key>UTTypeIdentifier</key><string>com.paulbalaji.flowstate.project</string>
    <key>UTTypeDescription</key><string>flowstate project</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    <key>UTTypeTagSpecification</key><dict>
      <key>public.filename-extension</key><array><string>flowstate</string></array>
    </dict>
  </dict></array>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>flowstate project</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>com.paulbalaji.flowstate.project</string></array>
  </dict></array>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>0.7.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>Import photographs from a memory card you choose.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "Built $app"
