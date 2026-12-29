import Foundation
import Testing
import TTYrantKit

/// Runs git for a test, off the main thread. The suites here run on the main
/// actor, and on CI each git run takes 100 to 200 ms: dozens of them in a row
/// held the main thread for seconds, and every test waiting on it timed out.
func git(_ arguments: [String], in directory: String) async -> Data? {
    await Task.detached { Git.run(arguments, in: directory) }.value
}

/// The temporary directory as git names it, `/private/var`: Foundation keeps
/// `/var`, even when asked to resolve links.
func realTemporaryDirectory() throws -> URL {
    let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path))
}
