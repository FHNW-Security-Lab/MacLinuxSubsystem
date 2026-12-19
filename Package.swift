// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacLinuxTerminal",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MLTShared", targets: ["MLTShared"]),
        .executable(name: "MacLinuxTerminalHost", targets: ["MLTHost"]),
        .executable(name: "mlt", targets: ["MLTCLI"])
    ],
    targets: [
        .target(
            name: "MLTShared",
            path: "Sources/MLTShared",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "CUSBBridge",
            path: "Sources/CUSBBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "MLTHost",
            dependencies: ["MLTShared", "CUSBBridge"],
            path: "Sources/MLTHost",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .executableTarget(
            name: "MLTCLI",
            dependencies: ["MLTShared"],
            path: "Sources/MLTCLI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
