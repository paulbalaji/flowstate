#!/bin/bash
# Called by build.zig with the actual output object from its dependency graph.
set -euo pipefail
cd "$(dirname "$0")/.."
action=$1
if [[ $action == library && $3 == FlowstateMac ]]; then
    # Only the crop cursor follows the live keyboard. A queued click carries its own modifiers.
    awk '
        FILENAME == "Sources/Flowstate/CropCanvas.swift" { sub(/func updateCursor\(command: Bool = NSEvent\.modifierFlags/, "") }
        /NSEvent[[:space:]]*\.[[:space:]]*modifierFlags/ {
            print FILENAME ":" FNR ": use the event’s modifierFlags for this action"
            exit 1
        }
        /(cornerRadius|xRadius|yRadius)[[:space:]]*[:(][[:space:]]*[0-9]/ {
            print FILENAME ":" FNR ": derive nested corners from Style"
            bad = 1
        }
        # File and row totals are not photo counts. Keep the noun with PhotoCount.
        /\\[(][^"\\]*[)] (other |new )?photos?([^[:alpha:]]|$)/ {
            print FILENAME ":" FNR ": use PhotoCount for photo labels"
            bad = 1
        }
        # Only the surface and control styles decide what sits behind a view.
        FILENAME !~ /\/(Style|Appearance)\.swift$/ && /\.(background|backgroundStyle)[[:space:]]*\([[:space:]]*(Color\(|(Color)?\.[a-zA-Z])/ {
            print FILENAME ":" FNR ": use PanelSurface or a shared control style"
            bad = 1
        }
        END { if (bad) exit 1 }
    ' Sources/Flowstate/*.swift >&2
    # Only Imaging.moveToTrash knows that a check has a Trash of its own.
    if [[ $(cat Sources/{Flowstate,Grain}/*.swift | grep -c trashItem) != 1 ]]; then
        grep -n trashItem Sources/{Flowstate,Grain}/*.swift >&2
        echo "Use Imaging.moveToTrash" >&2
        exit 1
    fi
fi
build=(swift build -c release)
unset FLOWSTATE_TIMING
if [[ $action == timing ]]; then
    # The hooks need a compile flag. Keep these objects away from the app's.
    export FLOWSTATE_TIMING=1
    build+=(--scratch-path .build/timing)
fi
# Zig shows the output of a step only when it ends, so each says how long it took and how much processing that was.
timed() { local TIMEFORMAT="Building $1 took %R s with %U s of processing"; time "${@:2}" >&2; }
if [[ $action == library && -n ${CI:-} ]]; then
    # CI compiles all that a job needs here, in one build beside the engine, and only links later. SwiftPM's own driver starts
    # on a program before its library is optimised, but a second build with it and with groups compiles everything again.
    # Files are optimised in six groups, on every core. A whole module takes more than twice as long, on one core for most of
    # it, and a compiler for each file reads SwiftUI every time. What people download is one module, which release.sh checks.
    targets="GrainZig Grain Checks KernelBench"
    [[ $3 == Grain ]] || targets="GrainZig Grain FlowstateCommand Flowstate AppChecks RenderPairs Screenshots FlowstateCLI"
    FLOWSTATE_TARGETS=$targets timed "$targets" "${build[@]}" --use-integrated-swift-driver -Xlinker -undefined -Xlinker dynamic_lookup \
        -Xswiftc -no-whole-module-optimization -Xswiftc -enable-batch-mode -Xswiftc -driver-batch-count -Xswiftc 6 && exit
    # SwiftPM stops at the first target that does not compile. One run of CI shows the errors of all of them.
    Scripts/check-swift.sh >&2 || true
    exit 1
fi
if [[ $action == library ]]; then timed "$3" "${build[@]}" "${@:2}"; exit; fi
if [[ $action == icon ]]; then
    xcrun swift Scripts/icon.swift .build/flowstate.iconset
    exec iconutil --convert icns .build/flowstate.iconset --output .build/flowstate.icns
fi
engine=$2
preview=$3
shift 3
bin=$("${build[@]}" --show-bin-path)
libraries=(-framework Metal -lsqlite3 -lxml2 -lz)
compile() {
    if [[ -n ${CI:-} ]]; then
        # SwiftPM gives the main function of each program a name of its own.
        timed "$1" xcrun swiftc -target arm64-apple-macosx14.0 @"$bin/$1.product/Objects.LinkFileList" "$engine" "$preview" \
            "${libraries[@]}" -Xlinker -alias -Xlinker "_$1_main" -Xlinker _main -o "$bin/$1"
        return
    fi
    local flag link=("$engine" "$preview" -framework Metal -lxml2 -lz) flags=()
    # SwiftPM says it was built for macOS 14, and macOS treats an app by the SDK it names. Say the same as the app.
    [[ $1 != AppChecks && $1 != Screenshots ]] || link+=(-platform_version macos 14.0 "$(xcrun --sdk macosx --show-sdk-version)")
    for flag in "${link[@]}"; do flags+=(-Xlinker "$flag"); done
    timed "$1" "${build[@]}" --product "$1" "${flags[@]}"
}
tool() {
    local name=$1
    shift
    compile "$name"
    "$bin/$name" "$@"
}

cli() {
    compile FlowstateCLI
    mkdir -p .build/bin
    cp "$bin/FlowstateCLI" .build/bin/flowstate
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
        [[ ${FLOWSTATE_PART:-0/2} == 0/2 ]] || exit 0
        python3 Scripts/stack.py "$bin/Checks" >&2
        compile KernelBench
        exit ;;
    app-checks)
        compile AppChecks
        cp "$bin/AppChecks" Resources/wordmark.svg Resources/howe-ridge.jpg .build/
        builtFor() { xcrun vtool -show-build "$1" | grep -E "platform|minos|sdk"; }
        [[ $(builtFor .build/AppChecks) == "$(builtFor .build/flowstate.app/Contents/MacOS/flowstate)" ]] ||
            { echo "AppChecks and the app name different versions of macOS" >&2; exit 1; }
        shasum -a 256 .build/flowstate.app/Contents/MacOS/flowstate | cut -d ' ' -f 1 > .build/AppChecks.app-sha256
        exit ;;
    tools)
        compile RenderPairs
        compile Screenshots
        cli
        cp "$bin/RenderPairs" "$bin/Screenshots" .build/
        if [[ ${GITHUB_REF_TYPE:-} == tag || ( -n ${CI:-} && -s $(dirname "$preview")/preview.metallib ) ]]; then
            # Take the library beside the exact object linked into the app.
            cp "$(dirname "$preview")"/preview.{metallib,sha256} .build/
            git rev-parse HEAD > .build/preview.commit
        fi
        exit ;;
    screenshots)
        compile Screenshots
        cp Resources/wordmark.svg "$bin/"
        "$bin/Screenshots" "$@"
        exit ;;
    render) tool RenderPairs "$@"; exit ;;
    cli) cli; exit ;;
    bench) tool KernelBench "$@"; exit ;;
    workflow) tool WorkflowBench "$@"; exit ;;
    timing) tool WindowBench "$@"; exit ;;
    app) ;;
    *) exit 2 ;;
esac

app=.build/flowstate.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/wordmark.svg Resources/howe-ridge.jpg LICENSE docs/jpegli-LICENSE.txt docs/opencv-LICENSE.txt docs/rawtoaces-LICENSE.txt "$app/Contents/Resources/"
mkdir -p "$app/Contents/Resources/films"
cp Zig/films/*.txt "$app/Contents/Resources/films/"
cp .build/flowstate.icns "$app/Contents/Resources/flowstate.icns"
xcrun swiftc -target arm64-apple-macosx14.0 "$1" "$bin/libFlowstateMac.a" "$engine" "$preview" \
    -Xlinker -dead_strip -Xlinker -S "${libraries[@]}" -framework AppKit \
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
  <key>CFBundleShortVersionString</key><string>0.19.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>Import photographs from a memory card you choose.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "Built $app"
