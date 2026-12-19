// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "TTYrant",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TTYrantUI", targets: ["TTYrantUI"]),
    ],
    dependencies: [
        // Pinned on purpose: the 2.0 API is still moving. Only SwiftTermEngine may import it.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        .target(name: "TTYrantKit"),
        .target(name: "TerminalEngine"),
        .target(
            name: "SwiftTermEngine",
            dependencies: ["TerminalEngine", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .target(
            name: "TTYrantUI",
            dependencies: ["TTYrantKit", "TerminalEngine", "SwiftTermEngine"]
        ),
        // The same entry point the Xcode app target compiles, runnable with `swift run`.
        .executableTarget(name: "TTYrantDev", dependencies: ["TTYrantUI"], path: "App"),
        .testTarget(name: "TTYrantKitTests", dependencies: ["TTYrantKit"]),
        .testTarget(name: "TerminalEngineTests", dependencies: ["TerminalEngine"]),
        .testTarget(name: "TTYrantUITests", dependencies: ["TTYrantUI"]),
    ],
    swiftLanguageModes: [.v6]
)
