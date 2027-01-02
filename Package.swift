// swift-tools-version: 6.0
import PackageDescription

// Only Scripts/host.sh timing sets this, in its own build directory.
let timing = Context.environment["FLOWSTATE_TIMING"] != nil

// Zig owns the executable. SwiftPM produces the Apple platform host and tools.
let package = Package(
    name: "Flowstate",
    platforms: [.macOS(.v14)],
    products: [.library(name: "FlowstateMac", type: .static, targets: ["Flowstate"])],
    targets: [
        .systemLibrary(name: "GrainZig", path: "Zig/include"),
        // Only Checks can exercise the group merge without a destination photo.
        .target(name: "Grain", dependencies: ["GrainZig"], swiftSettings: [.unsafeFlags(["-enable-testing"])],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        // -enable-testing lets AppChecks reach the internals of the same library that the app ships with.
        .target(name: "Flowstate", dependencies: ["Grain", "GrainZig", "FlowstateCommand"],
                swiftSettings: [.unsafeFlags(["-enable-testing"])] + (timing ? [.define("TIMING")] : [])),
        // Without optimisation this builds in a third of the time, and the app it checks is the same. Checks compares pixels
        // itself: there the run takes longer than the build saves.
        .executableTarget(name: "AppChecks", dependencies: ["Flowstate", "FlowstateCommand", "Grain", "GrainZig"], swiftSettings: [.unsafeFlags(["-Onone"])]),
        .executableTarget(name: "Screenshots", dependencies: ["Flowstate", "Grain"]),
        .executableTarget(name: "RenderPairs", dependencies: ["Grain", "GrainZig"]),
        .target(name: "FlowstateCommand", dependencies: ["Grain", "GrainZig"]),
        .executableTarget(name: "FlowstateCLI", dependencies: ["FlowstateCommand"]),
        .executableTarget(name: "KernelBench", dependencies: ["Grain"]),
        .executableTarget(name: "WorkflowBench", dependencies: ["Grain"]),
        .executableTarget(name: "Checks", dependencies: ["Grain", "GrainZig"])
    ] + (timing ? [.executableTarget(name: "WindowBench", dependencies: ["Flowstate", "Grain"])] : [])
)

// CI builds what one job needs and nothing else, in a single build. Scripts/host.sh names the targets.
if let names = Context.environment["FLOWSTATE_TARGETS"]?.split(separator: " ").map(String.init) {
    package.targets.removeAll { !names.contains($0.name) }
    if !names.contains("Flowstate") { package.products = [] }
}
