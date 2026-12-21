import Foundation
import TTYrantKit

/// Runs git for a test, off the main thread. The suites here run on the main
/// actor, and on CI each git run takes 100 to 200 ms: dozens of them in a row
/// held the main thread for seconds, and every test waiting on it timed out.
func git(_ arguments: [String], in directory: String) async -> Data? {
    await Task.detached { Git.run(arguments, in: directory) }.value
}
