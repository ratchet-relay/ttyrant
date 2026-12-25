import Foundation
import Security

/// The plugins that come with the app.
///
/// Being in the app's folder proves nothing: macOS starts an app that had a
/// file added or changed since it was signed. So the ids are named here, and
/// the app's signature, which covers their files, is checked before one starts.
public enum BundledPlugins {
    public static let ids = ["github-issues", "jira"]

    /// Where the app at `bundle` keeps them.
    public static func folder(in bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Resources/Plugins")
    }

    /// Why the plugins in the app at `bundle` must not be started; nil when
    /// they may. Reads the whole app, so not for the main thread.
    @Sendable public static func problem(in bundle: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
            SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
        else {
            return "TTYrant was changed after it was signed, so the plugins in it are not started. Install it again."
        }
        return nil
    }
}
