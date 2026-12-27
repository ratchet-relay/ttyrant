import Darwin
import Foundation
import Security

/// Tells a bad signature from one that could not be checked.
enum SignatureCheck {
    /// What a check answers, and whether plenty of file handles were free before and after it.
    static func run(_ check: () -> OSStatus) -> (status: OSStatus, hadRoom: Bool) {
        let hadRoom = hasRoom
        let status = check()
        return (status, hadRoom && hasRoom)
    }

    /// Whether the code is known to be unsigned or not as it was signed. The
    /// status alone does not tell: when the app runs out of file handles
    /// halfway, macOS can take a file it could not open for a changed one, and
    /// say so of code that is intact.
    static func isBad(_ status: OSStatus, hadRoom: Bool) -> Bool {
        hadRoom && bad.contains(status)
    }

    private static let bad: Set<OSStatus> = [
        errSecCSUnsigned, errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSSignatureUnsupported,
        errSecCSBadDictionaryFormat, errSecCSResourcesNotSealed, errSecCSResourcesNotFound, errSecCSResourcesInvalid,
        errSecCSBadResource, errSecCSResourceRulesInvalid, errSecCSBadObjectFormat, errSecCSInfoPlistFailed,
        errSecCSNoMainExecutable, errSecCSBadBundleFormat, errSecCSResourceDirectoryFailed, errSecCSUnsignedNestedCode,
        errSecCSBadNestedCode, errSecCSResourceNotSupported, errSecCSRegularFile, errSecCSUnsealedAppRoot,
        errSecCSAmbiguousBundleFormat, errSecCSBadMainExecutable, errSecCSBadFrameworkVersion,
        errSecCSUnsealedFrameworkRoot, errSecCSInvalidSymlink,
    ]

    /// Whether plenty of file handles are free: a check was seen to need 7.
    /// Counts them without opening any.
    private static var hasRoom: Bool {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return false }
        let size = MemoryLayout<proc_fdinfo>.stride
        let most = Int(min(limit.rlim_cur, 65536))
        var open = [proc_fdinfo](repeating: proc_fdinfo(), count: most)
        let used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &open, Int32(most * size))
        return used > 0 && Int(used) / size + 32 <= most
    }
}
