import Foundation
import Security
import TTYrantKit

/// Who signed a plugin's programs, as Apple vouches for it. It says who made
/// the plugin, not that it is safe.
public struct PluginDeveloper: Codable, Equatable, Sendable {
    public var name: String
    /// Apple's id for them. Names can change and need not be unique.
    public var team: String

    public init(name: String, team: String) {
        self.name = name
        self.team = team
    }
}

/// What can be said of a native program without running it.
enum PluginSignature {
    enum Problem: Error {
        case unsigned
        case altered
        /// macOS does not trust who signed it, such as when Apple revoked their certificate.
        case untrusted
        /// It could not be found out. Trying again can help.
        case unchecked
    }

    /// Whether macOS would load it as a program or a library, by its content.
    /// Object files and debug symbols are not run, and nobody signs them.
    /// Throws when the file cannot be read.
    static func isNative(_ file: URL) throws -> Bool {
        let head: Data?
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            head = try handle.read(upToCount: 16)
        } catch {
            throw Problem.unchecked
        }
        guard let head, head.count == 16 else { return false }
        func number(_ offset: Int) -> UInt32 {
            head.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
        }
        let objectOrSymbols: Set<UInt32> = [1, 10]
        switch number(0) {
        case 0xcafe_babe, 0xcafe_babf:
            // Java classes begin the same way, with a version of 45 or more where the count is.
            return number(4) < 45
        case 0xcffa_edfe, 0xcefa_edfe:
            return !objectOrSymbols.contains(number(12).byteSwapped)
        case 0xfeed_facf, 0xfeed_face:
            return !objectOrSymbols.contains(number(12))
        default:
            return false
        }
    }

    private static let developerID = """
        anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """

    /// What macOS says of a signature whose certificate or notarization it does not accept.
    private static let distrusted: Set<OSStatus> = [
        errSecCSSignatureUntrusted, errSecCSRevokedNotarization, errSecCertificateRevoked, errSecCertificateExpired,
        errSecNotTrusted, OSStatus(CSSMERR_TP_CERT_REVOKED), OSStatus(CSSMERR_TP_CERT_EXPIRED),
        OSStatus(CSSMERR_TP_NOT_TRUSTED),
    ]

    /// What the answer of a check says is wrong with a program; nil when nothing is.
    static func problem(_ status: OSStatus, hadRoom: Bool) -> Problem? {
        if status == errSecSuccess { return nil }
        if hadRoom, distrusted.contains(status) { return .untrusted }
        guard SignatureCheck.isBad(status, hadRoom: hadRoom) else { return .unchecked }
        return status == errSecCSUnsigned ? .unsigned : .altered
    }

    /// Whether a program with a good signature has one of a Developer ID, by
    /// the answer of the check for that.
    static func isDeveloperID(_ status: OSStatus, hadRoom: Bool) throws -> Bool {
        if status == errSecSuccess { return true }
        guard hadRoom, status == errSecCSReqFailed else { throw Problem.unchecked }
        return false
    }

    /// Who signed it with a Developer ID; nil for any other signature. Throws
    /// when it has none, is not trusted, or was changed since, in any of its architectures, and
    /// when that could not be found out.
    static func developer(of program: URL) throws -> PluginDeveloper? {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        let validity = SignatureCheck.run {
            let status = SecStaticCodeCreateWithPath(program as CFURL, [], &code)
            guard status == errSecSuccess, let code else { return status == errSecSuccess ? errSecCSInternalError : status }
            return SecStaticCodeCheckValidity(code, flags, nil)
        }
        if let problem = problem(validity.status, hadRoom: validity.hadRoom) { throw problem }
        var requirement: SecRequirement?
        guard let code, SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
            let requirement
        else { throw Problem.unchecked }
        let origin = SignatureCheck.run { SecStaticCodeCheckValidity(code, flags, requirement) }
        guard try isDeveloperID(origin.status, hadRoom: origin.hadRoom) else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess
        else { throw Problem.unchecked }
        guard let information = information as? [String: Any],
            let team = information[kSecCodeInfoTeamIdentifier as String] as? String,
            let leaf = (information[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
            let summary = SecCertificateCopySubjectSummary(leaf) as String?
        else { return nil }
        // "Developer ID Application: Dana Example (TEAM123456)"
        var name = summary.replacingOccurrences(of: "Developer ID Application: ", with: "")
        if name.hasSuffix(" (\(team))") { name.removeLast(team.count + 3) }
        return PluginDeveloper(name: name, team: team)
    }

    /// Asks Apple, through `codesign`: the Security framework answers only
    /// from what this Mac has asked before, and says no for a program that is new to it.
    /// Throws when `codesign` gives no answer, in time or at all.
    @Sendable static func isNotarized(_ program: URL) throws -> Bool {
        let result = try? Tool.run(
            "/usr/bin/codesign",
            ["--verify", "--strict", "--check-notarization", "-R", "=notarized", program.path], timeLimit: 15)
        return try isNotarized(status: result?.status)
    }

    /// `codesign` ends with 3 for a good signature that does not meet the requirement.
    static func isNotarized(status: Int32?) throws -> Bool {
        switch status {
        case 0: true
        case 3: false
        default: throw Problem.unchecked
        }
    }
}

/// Runs one of macOS's own programs and waits for it. Not for the main thread.
enum Tool {
    /// `keepsErrors` puts what it says is wrong in the output too.
    static func run(
        _ path: String, _ arguments: [String], timeLimit: TimeInterval? = nil, keepsErrors: Bool = false
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        if keepsErrors { process.standardError = output } else { process.standardError = FileHandle.nullDevice }
        let exit = ProcessExit(of: process)
        try process.run()
        if let timeLimit {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit) {
                if process.isRunning { process.terminate() }
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
