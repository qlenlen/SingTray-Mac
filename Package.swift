// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SingTray",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SingTray", targets: ["SingTray"])
    ],
    targets: [
        .target(
            name: "CSecurityHelper",
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "SingTray",
            dependencies: ["CSecurityHelper"]
        )
    ]
)
