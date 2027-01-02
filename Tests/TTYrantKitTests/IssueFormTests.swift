import Foundation
import Testing
@testable import TTYrantKit

struct IssueFormTests {
    private static let forms = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".github/ISSUE_TEMPLATE")

    private func report(version: String?, patch: Int = 0, isAppleSilicon: Bool = true) -> URL {
        IssueForm.bugReport(
            version: version, macOS: OperatingSystemVersion(majorVersion: 26, minorVersion: 2, patchVersion: patch),
            isAppleSilicon: isAppleSilicon)
    }

    private func query(_ url: URL) throws -> [String: String] {
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func bugReportFillsInTheVersions() {
        #expect(
            report(version: "0.6.1").absoluteString
                == "https://github.com/ratchet-relay/ttyrant/issues/new?template=bug_report.yml&version=0.6.1&macos=macOS%2026.2&chip=Apple%20silicon")
    }

    @Test func macOSPatchIsNamedWhenThereIsOne() throws {
        #expect(try query(report(version: "0.6.1", patch: 1))["macos"] == "macOS 26.2.1")
    }

    @Test(arguments: [nil, "0.0.0", "0.6.999"]) func buildThatIsNotAReleaseLeavesTheVersionToThePerson(version: String?) throws {
        #expect(try query(report(version: version))["version"] == nil)
    }

    /// The form ignores a field it does not have, so a renamed one would go unnoticed.
    @Test func formsHaveWhatTheLinksName() throws {
        for isAppleSilicon in [true, false] {
            var fields = try query(report(version: "0.6.1", isAppleSilicon: isAppleSilicon))
            let named = fields.removeValue(forKey: "template")
            let template = try #require(named)
            let form = try String(contentsOf: Self.forms.appendingPathComponent(template), encoding: .utf8)
            for name in fields.keys { #expect(form.contains("id: \(name)\n"), "\(template) has no field \(name)") }
            let chip = try #require(fields["chip"])
            #expect(form.contains("- \(chip)\n"))
        }
        let template = try #require(query(IssueForm.featureRequest)["template"])
        #expect(FileManager.default.fileExists(atPath: Self.forms.appendingPathComponent(template).path))
    }
}
