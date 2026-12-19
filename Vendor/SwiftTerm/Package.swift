// swift-tools-version:6.2

// SwiftTerm as TTYrant builds it: the library alone, for the Mac. See
// VENDORED.md for where it came from and what was changed.

import PackageDescription

let package = Package(
    name: "SwiftTerm",
    platforms: [.macOS(.v11)],
    products: [
        .library(name: "SwiftTerm", targets: ["SwiftTerm"]),
    ],
    targets: [
        .target(
            name: "SwiftTerm",
            path: "Sources/SwiftTerm",
            exclude: [
                "Mac/README.md",
                "Apple/Metal/Shaders.metal",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
