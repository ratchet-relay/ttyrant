import Foundation
import Security

/// Why a plugin must not be started.
public enum PluginObjection: Equatable, Sendable {
    /// It stays so until something is done about it.
    case unfit(String)
    /// It could not be found out whether it may. Asking again later can help.
    case unknown(String)
}

/// The plugins that come with the app.
///
/// Being in the app's folder proves nothing: macOS starts an app that had a
/// file added or changed since it was signed. So the ids are named here, and
/// the app's signature, which covers their files, is checked before one starts.
public enum BundledPlugins {
    public static let ids = ["github", "jira"]
    /// Ids that development builds had for some of them, and what each is now:
    /// what was saved under the old one is the new one's.
    public static let renamed = ["github-issues": "github"]

    /// Where the app at `bundle` keeps them.
    public static func folder(in bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Resources/Plugins")
    }

    /// Why the plugins in the app at `bundle` must not be started; nil when
    /// they may. Reads the whole app, so not for the main thread.
    @Sendable public static func problem(in bundle: URL) -> PluginObjection? {
        let (status, hadRoom) = SignatureCheck.run { check(bundle) }
        return objection(to: status, hadRoom: hadRoom)
    }

    private static func check(_ bundle: URL) -> OSStatus {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(bundle as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return status == errSecSuccess ? errSecCSInternalError : status }
        return SecStaticCodeCheckValidity(code, [], nil)
    }

    /// What the answer of a check means.
    static func objection(to status: OSStatus, hadRoom: Bool) -> PluginObjection? {
        if status == errSecSuccess { return nil }
        if SignatureCheck.isBad(status, hadRoom: hadRoom) {
            return .unfit("TTYrant was changed after it was signed, so the plugins in it are not started. Install it again.")
        }
        return .unknown("TTYrant could not check its own signature, so the plugins in it are not started yet. It will try again.")
    }

    private static let queue = DispatchQueue(label: "ttyrant.bundled-plugins", qos: .utility)

    /// What `objection` says, asked on a thread of its own. macOS checks a
    /// signature on other threads and waits for them. Asked on the few that
    /// Swift's tasks share, checks that hold them all wait forever, and every
    /// other task with them.
    public static func ask(_ objection: @escaping @Sendable () -> PluginObjection?) async -> PluginObjection? {
        await withCheckedContinuation { answer in
            queue.async { answer.resume(returning: objection()) }
        }
    }
}
