import Foundation
import GitHubAPI

/// What a pull request's URL on github.com names.
struct PullRequestURL {
    var repository: GitHubRepository
    var number: Int

    /// Nil for any other URL.
    init?(_ url: String) {
        guard let match = url.wholeMatch(of: /https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\/pull\/([0-9]+)/),
            let number = Int(match.3)
        else { return nil }
        repository = GitHubRepository(owner: String(match.1), name: String(match.2))
        self.number = number
    }

    /// Those that a command which opens pull requests has opened, from what it
    /// printed. Not one that `gh` says is there already: Claude Code has a
    /// command's errors among the rest.
    static func opened(in output: String) -> [String] {
        all(in: output.replacing(/a pull request for branch .* already exists:\s*\S+/, with: ""))
    }

    /// The pull requests' URLs in a piece of text, such as what
    /// `gh pr create` printed, in order and each once.
    static func all(in text: String) -> [String] {
        let pattern = /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[0-9]+/
        var found: [String] = []
        for match in text.matches(of: pattern) where !found.contains(String(match.output)) {
            found.append(String(match.output))
        }
        return found
    }
}
