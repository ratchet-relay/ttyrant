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
    guard (try? xcrun.run()) != nil else { return "15.0" }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return version.isEmpty ? "15.0" : version
}()

let package = Package(
    name: "TTYrant",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TTYrantUI", targets: ["TTYrantUI"]),
        // Copied into the app by the Xcode project, with its plugin.json.
        .executable(name: "github", targets: ["github"]),
        .executable(name: "jira", targets: ["jira"]),
    ],
    dependencies: [
        // Parses Claude's Markdown for the review tab; see THIRD_PARTY_NOTICES.md.
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0"),
        // Our patched copy of 1.99.6; see Vendor/SwiftTerm/VENDORED.md. Only SwiftTermEngine may import it.
        .package(path: "Vendor/SwiftTerm"),
        // Checks for, downloads and installs new releases; see decisions.md, "Updates".
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.2"),
        // Reads a text with a TextMate grammar; see Vendor/shiki-swift/VENDORED.md. Only GrammarSyntax may import it.
        .package(path: "Vendor/shiki-swift"),
    ],
    targets: [
        .target(name: "TTYrantKit", dependencies: ["LocalGit", "PluginKit", .product(name: "Markdown", package: "swift-markdown")]),
        // Runs the system's git. For the app and for plugins.
        .target(name: "LocalGit"),
        .target(name: "TerminalEngine"),
        // A TextMate grammar as a syntax an editor can read with. No AppKit.
        .target(name: "GrammarSyntax", dependencies: ["TTYrantKit", .product(name: "ShikiCore", package: "shiki-swift")]),
        // A form's fields as data: what a database connection and a plugin's settings are drawn from.
        .target(name: "SettingFields"),
        // The messages between the app and a plugin, and a plugin's side of them.
        .target(name: "PluginKit"),
        // Starts plugins, asks them things and stops them. No AppKit, and nothing of any one plugin.
        .target(name: "PluginHost", dependencies: ["PluginKit", "SettingFields", "TTYrantKit"]),
        // Asks GitHub's API, with a token it is given. No AppKit, and nothing of plugins.
        .target(name: "GitHubAPI", path: "Plugins/GitHubAPI"),
        .executableTarget(
            name: "github", dependencies: ["PluginKit", "GitHubAPI", "LocalGit"], path: "Plugins/github", exclude: ["plugin.json", "logo.png", "mark.svg"]),
        .executableTarget(
            name: "jira", dependencies: ["PluginKit", .product(name: "Markdown", package: "swift-markdown")], path: "Plugins/jira", exclude: ["plugin.json", "logo.png", "mark.svg"]),
        // What the app knows of any database. No client library, no AppKit.
        .target(name: "DatabaseDriver", dependencies: ["SettingFields"]),
        // OpenSSL, static, for both chips, one copy for every client library
        // that needs it; made by Tools/build-openssl.sh. Nothing imports it.
        .binaryTarget(name: "COpenSSL", path: "Vendor/openssl/openssl.xcframework"),
        // libpq, static, for both chips; made by Tools/build-libpq.sh.
        .binaryTarget(name: "CLibPQ", path: "Vendor/libpq/libpq.xcframework"),
        // Only PostgresDriver may import CLibPQ.
        .target(name: "PostgresDriver", dependencies: ["DatabaseDriver", "CLibPQ", "COpenSSL"]),
        // MariaDB Connector/C, static, for both chips; made by Tools/build-mariadb.sh.
        .binaryTarget(name: "CMariaDB", path: "Vendor/mariadb/mariadb.xcframework"),
        // Only MySQLDriver may import CMariaDB.
        .target(name: "MySQLDriver", dependencies: ["DatabaseDriver", "CMariaDB", "COpenSSL"]),
        // FreeTDS's db-lib, for SQL Server, static, for both chips; made by Tools/build-freetds.sh.
        .binaryTarget(name: "CFreeTDS", path: "Vendor/freetds/freetds.xcframework"),
        // Only SQLServerDriver may import CFreeTDS.
        .target(name: "SQLServerDriver", dependencies: ["DatabaseDriver", "CFreeTDS", "COpenSSL"]),
        .target(
            name: "SwiftTermEngine",
            dependencies: ["TerminalEngine", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .target(
            name: "TTYrantUI",
            dependencies: [
                "TTYrantKit", "TerminalEngine", "SwiftTermEngine", "GrammarSyntax", "DatabaseDriver", "PostgresDriver",
                "MySQLDriver", "SQLServerDriver", "PluginHost", "SettingFields",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources")]
        ),
        // The same entry point the Xcode app target compiles, runnable with `swift run`.
        .executableTarget(
            name: "TTYrantDev", dependencies: ["TTYrantUI", "github", "jira"], path: "App",
            // The app icon, which only the Xcode app target can use.
            exclude: ["Assets.car", "AppIconFramed.icns"],
            // SwiftPM stamps the binary as built with the deployment target's
            // SDK, and AppKit then gives it the look of that system, not the
            // one it runs on. Say which SDK it really is, as Xcode does.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "15.0", "-Xlinker", sdkVersion])]),
        // Stands in for GitHub's API in the tests of what asks it.
        .target(name: "FakeGitHubAPI", dependencies: ["GitHubAPI"], path: "Tests/FakeGitHubAPI"),
        .testTarget(name: "TTYrantKitTests", dependencies: ["TTYrantKit"]),
        .testTarget(name: "TerminalEngineTests", dependencies: ["TerminalEngine"]),
        // The C grammar the tests read with. No grammar comes with the app.
        .target(name: "TestGrammars", path: "Tests/TestGrammars", exclude: ["LICENSE-c.json.txt"], resources: [.copy("c.json")]),
        .testTarget(name: "GrammarSyntaxTests", dependencies: ["GrammarSyntax", "TTYrantKit", "TestGrammars"]),
        // Linked into the tests that show windows, to keep them out of the user's sight.
        .target(name: "HiddenWindows", path: "Tests/HiddenWindows"),
        .testTarget(name: "TTYrantUITests", dependencies: ["TTYrantUI", "PluginHost", "PluginKit", "HiddenWindows", "github", "GitHubAPI", "FakeGitHubAPI", "TestGrammars", "test-plugin"]),
        // A plugin that misbehaves on request. Never shipped.
        .executableTarget(name: "test-plugin", dependencies: ["PluginKit"], path: "Tests/TestPlugin"),
        .testTarget(name: "PluginHostTests", dependencies: ["PluginHost", "PluginKit", "TerminalEngine", "test-plugin", "github", "jira"]),
        .testTarget(name: "GitHubTests", dependencies: ["github", "GitHubAPI", "LocalGit", "PluginKit", "FakeGitHubAPI"]),
        .testTarget(name: "JiraTests", dependencies: ["jira", "PluginKit"]),
        // The plugin's own sign-in: the browser's way back, tokens and their renewal, and the GitHub CLI's.
        .testTarget(name: "GitHubSignInTests", dependencies: ["github"]),
        .testTarget(name: "DatabaseDriverTests", dependencies: ["DatabaseDriver"]),
        .testTarget(name: "PostgresDriverTests", dependencies: ["PostgresDriver", "TTYrantUI", "HiddenWindows"]),
        // The library as built and patched here, with the driver's handlers and its reading of values.
        .testTarget(
            name: "FreeTDSTests", dependencies: ["CFreeTDS", "COpenSSL", "DatabaseDriver", "SQLServerDriver"], exclude: ["entra-server.py"]),
        .testTarget(name: "SQLServerDriverTests", dependencies: ["CFreeTDS", "SQLServerDriver", "TTYrantUI", "HiddenWindows"]),
        .testTarget(name: "MySQLDriverTests", dependencies: ["MySQLDriver", "TTYrantUI", "HiddenWindows"]),
    ],
    swiftLanguageModes: [.v6]
)

// On Linux there is only the SQL Server driver with its tests: CI runs them there, next to a
// real server, which does not run on macOS (Tools/test-sqlserver-linux.sh). FreeTDS is the same
// source with the same patch, built by that script, and Tests/Linux stands in for what the
// driver uses of macOS.
#if os(Linux)
package.products = []
package.dependencies = []
package.targets = [
    .target(name: "Darwin", path: "Tests/Linux/Darwin"),
    .target(name: "SettingFields"),
    .target(name: "DatabaseDriver", dependencies: ["SettingFields", "Darwin"]),
    .systemLibrary(name: "CFreeTDS", path: ".build/freetds/CFreeTDS"),
    .target(name: "SQLServerDriver", dependencies: ["DatabaseDriver", "CFreeTDS", "Darwin"]),
    .testTarget(name: "FreeTDSTests", dependencies: ["CFreeTDS", "SQLServerDriver", "Darwin"], exclude: ["entra-server.py"]),
    .testTarget(name: "SQLServerDriverTests", dependencies: ["CFreeTDS", "SQLServerDriver", "Darwin"]),
]
#endif

// A warning fails the build, so that none pile up unseen. What a new SDK deprecates stays a
// warning, or raising the Xcode version would mean fixing all of it first. The packages in
// Vendor have manifests of their own and are left out.
for target in package.targets where target.type != .binary && target.type != .system {
    target.swiftSettings = (target.swiftSettings ?? []) + [
        .treatAllWarnings(as: .error),
        .treatWarning("DeprecatedDeclaration", as: .warning),
    ]
}
