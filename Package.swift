// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SnappyDB",
    platforms: [.iOS(.v18), .macOS(.v15), .tvOS(.v18), .watchOS(.v11), .visionOS(.v2)],
    products: [
        // Tier 1, Basic: JSON files, SQLite, UserDefaults, local blobs, queries, change streams, migrations
        .library(name: "SnappyDB", targets: ["SnappyDB"]),
        // Tier 2, Advanced: encryption, Keychain, backups, iCloud blobs, app groups
        .library(name: "SnappyDBAdvanced", targets: ["SnappyDBAdvanced"]),
        // Tier 3, BaaS: Supabase sync
        .library(name: "SnappyDBSupabase", targets: ["SnappyDBSupabase"])
    ],
    targets: [
        .target(name: "SnappyDB"),
        .target(name: "SnappyDBAdvanced", dependencies: ["SnappyDB"]),
        .target(name: "SnappyDBSupabase", dependencies: ["SnappyDB", "SnappyDBAdvanced"]),
        .testTarget(
            name: "SnappyDBTests",
            dependencies: ["SnappyDB", "SnappyDBAdvanced", "SnappyDBSupabase"],
            resources: [.copy("Fixtures")]
        )
    ]
)
