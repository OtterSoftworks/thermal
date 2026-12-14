// swift-tools-version: 6.0
// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

let package = Package(
    name: "Thermal",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SMCKit", targets: ["SMCKit"]),
        .library(name: "ThermalCore", targets: ["ThermalCore"]),
        .executable(name: "thermald", targets: ["thermald"]),
        .executable(name: "fanctl", targets: ["fanctl"]),
        .executable(name: "Thermal", targets: ["ThermalApp"]),
    ],
    targets: [
        // C shim for the AppleSMC user client and IOHIDEventSystem thermal sensors.
        .target(
            name: "CSMC",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(name: "SMCKit", dependencies: ["CSMC", "ThermalCore"]),
        // Pure model and control logic: no I/O, fully unit-tested.
        .target(name: "ThermalCore"),
        .executableTarget(
            name: "thermald",
            dependencies: ["SMCKit", "ThermalCore"]
        ),
        .executableTarget(
            name: "fanctl",
            dependencies: ["CSMC", "SMCKit", "ThermalCore"]
        ),
        // Menu bar app (bundled into Thermal.app by Scripts/bundle-app.sh).
        .executableTarget(
            name: "ThermalApp",
            dependencies: ["ThermalCore"]
        ),
        .testTarget(name: "ThermalCoreTests", dependencies: ["ThermalCore"]),
        // The daemon's SMC-facing parts (FanDriver) against a fake SMC.
        .testTarget(name: "ThermaldTests", dependencies: ["thermald", "SMCKit", "ThermalCore"]),
    ]
)
