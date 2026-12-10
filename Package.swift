// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Draft",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SMCKit", targets: ["SMCKit"]),
        .executable(name: "fanctl", targets: ["fanctl"]),
    ],
    targets: [
        .target(
            name: "CSMC",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(name: "SMCKit", dependencies: ["CSMC"]),
        .executableTarget(name: "fanctl", dependencies: ["SMCKit"]),
    ]
)
