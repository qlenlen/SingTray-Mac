// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SingTray",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SingTray", targets: ["SingTray"]),
        .executable(name: "SingTrayHelper", targets: ["SingTrayHelper"])
    ],
    targets: [
        .target(
            name: "CSecurityHelper",
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "SingTrayHelper",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "SingTray",
            dependencies: ["CSecurityHelper"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
