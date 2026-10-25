// swift-tools-version: 6.0
// Local wrapper around SQLCipher.swift 4.18.0 to replace its deprecated watchOS v4 declaration.
import PackageDescription

let package = Package(
    name: "SQLCipher",
    platforms: [
        .iOS(.v12),
        .macOS(.v10_13),
        .macCatalyst(.v13),
        .watchOS(.v9),
        .tvOS(.v12),
        .visionOS(.v1)
    ],
    products: [
        .library(name: "SQLCipher", targets: ["SQLCipher"])
    ],
    targets: [
        .binaryTarget(
            name: "SQLCipher",
            url: "https://github.com/sqlcipher/SQLCipher.swift/releases/download/4.18.0/SQLCipher.xcframework.zip",
            checksum: "904823c0e8ccd8e9c21a871238470e9ac57c7c20ff17341171008c32230154cb"
        )
    ]
)
