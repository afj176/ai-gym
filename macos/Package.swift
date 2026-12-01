// swift-tools-version:5.10
// AI Gym for macOS. The Windows app is the reference; see shared/CONTRACTS.md.
//   swift build -c release && scripts/build-app.sh     (on a Mac)
//   swift run AiGymChecks                               (anywhere Swift runs, including Linux)
import PackageDescription

var products: [Product] = [.executable(name: "AiGymChecks", targets: ["AiGymChecks"])]
var targets: [Target] = [
    // Foundation only, so the contracts can be checked on Linux as well as macOS.
    .target(name: "AiGymCore", path: "Sources/AiGymCore"),
    .executableTarget(name: "AiGymChecks", dependencies: ["AiGymCore"], path: "Sources/AiGymChecks"),
]
#if os(macOS)
products.append(.executable(name: "AiGym", targets: ["AiGym"]))
targets.append(.executableTarget(name: "AiGym", dependencies: ["AiGymCore"], path: "Sources/AiGym"))
#endif

let package = Package(
    name: "AiGym",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
