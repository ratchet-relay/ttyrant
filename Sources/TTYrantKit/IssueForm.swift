import Foundation

/// The forms on GitHub where people report a bug or ask for a feature. The app only opens
/// them in the browser: the person sees what is filled in, and sends it.
public enum IssueForm {
    private static let page = "https://github.com/ratchet-relay/ttyrant/issues/new"

    /// The bug report, with what the app knows filled in. The names of the fields are their ids
    /// in `.github/ISSUE_TEMPLATE/bug_report.yml`, and the chip is one of its options.
    ///
    /// The version is left out for a build that is not a release, which has none, 0.0.0 or the
    /// X.Y.999 of `Tools/install.sh`: the form then asks for it, and takes a commit.
    public static func bugReport(version: String?, macOS: OperatingSystemVersion, isAppleSilicon: Bool) -> URL {
        var system = "macOS \(macOS.majorVersion).\(macOS.minorVersion)"
        if macOS.patchVersion > 0 { system += ".\(macOS.patchVersion)" }
        var fields = [
            URLQueryItem(name: "macos", value: system),
            URLQueryItem(name: "chip", value: isAppleSilicon ? "Apple silicon" : "Intel"),
        ]
        if let version, version != "0.0.0", !version.hasSuffix(".999") { fields.insert(URLQueryItem(name: "version", value: version), at: 0) }
        return url(template: "bug_report.yml", fields)
    }

    public static let featureRequest = url(template: "feature_request.yml", [])

    /// Whether the Mac has Apple silicon, also when the app is the Intel one and runs in Rosetta.
    public static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }

    private static func url(template: String, _ fields: [URLQueryItem]) -> URL {
        URL(string: page)!.appending(queryItems: [URLQueryItem(name: "template", value: template)] + fields)
    }
}
