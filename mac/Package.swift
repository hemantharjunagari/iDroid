// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IDroidMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "IDroidProtocol", targets: ["IDroidProtocol"]),
        .executable(name: "IDroidMac", targets: ["IDroidMac"])
    ],
    targets: [
        .target(
            name: "IDroidProtocol",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "IDroidMac",
            dependencies: ["IDroidProtocol"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "IDroidProtocolTests",
            dependencies: ["IDroidProtocol"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
