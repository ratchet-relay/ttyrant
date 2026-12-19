// swift-tools-version:6.2
import Foundation
import PackageDescription

/// The version of the macOS SDK in use, for the linker flag below.
let sdkVersion: String = {
    let xcrun = Process()
    let output = Pipe()
    xcrun.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    xcrun.arguments = ["--sdk", "macosx", "--show-sdk-version"]
    xcrun.standardOutput = output
    xcrun.standardError = Pipe()
    guard (try? xcrun.run()) != nil else { return "14.0" }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return version.isEmpty ? "14.0" : version
}()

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
        .executableTarget(
            name: "TTYrantDev", dependencies: ["TTYrantUI"], path: "App",
            // SwiftPM stamps the binary as built with the deployment target's
            // SDK, and AppKit then gives it the look of that system, not the
            // one it runs on. Say which SDK it really is, as Xcode does.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "14.0", "-Xlinker", sdkVersion])]),
        .testTarget(name: "TTYrantKitTests", dependencies: ["TTYrantKit"]),
        .testTarget(name: "TerminalEngineTests", dependencies: ["TerminalEngine"]),
        .testTarget(name: "TTYrantUITests", dependencies: ["TTYrantUI"]),
    ],
    swiftLanguageModes: [.v6]
)
