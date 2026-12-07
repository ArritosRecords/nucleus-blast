// swift-tools-version: 6.0
import PackageDescription

// Nucleus Blast · Logic Pro + Suno MCP. Serveur natif d'Arritos Records.
let package = Package(
    name: "NucleusBlast",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "nucleus-blast", targets: ["nucleus-blast"]),
        .library(name: "NucleusBlastKit", targets: ["NucleusBlastKit"]),
    ],
    dependencies: [
        // Bibliothèque officielle du protocole MCP en Swift.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.11.0"),
    ],
    targets: [
        // Tout le serveur : cœur, commandes, coque MCP.
        .target(
            name: "NucleusBlastKit",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            path: "Sources/NucleusBlastKit",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreMIDI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
            ]
        ),
        // Le programme : une ligne qui lance le serveur.
        .executableTarget(
            name: "nucleus-blast",
            dependencies: ["NucleusBlastKit"],
            path: "Sources/nucleus-blast",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "NucleusBlastKitTests",
            dependencies: ["NucleusBlastKit", .product(name: "MCP", package: "swift-sdk")],
            path: "Tests/NucleusBlastKitTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
