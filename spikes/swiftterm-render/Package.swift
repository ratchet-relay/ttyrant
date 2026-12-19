// swift-tools-version:6.2
import PackageDescription

// Throwaway spike: one window, one SwiftTerm view, a login shell.
let package = Package(
    name: "RenderSpike",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        .executableTarget(
            name: "RenderSpike",
            dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/RenderSpike"
        ),
    ],
    swiftLanguageModes: [.v5]
)
