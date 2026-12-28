// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HermesWX",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "HermesWX", targets: ["HermesWX"]),
    ],
    targets: [
        .executableTarget(
            name: "HermesWX",
            path: "Sources/HermesWX",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("WebKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
    ]
)
