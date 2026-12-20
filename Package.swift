// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "AutoMount",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "AutoMount",
            path: "Sources/AutoMount",
            linkerSettings: [
                .linkedFramework("NetFS"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SystemConfiguration"),
            ]
        )
    ]
)
