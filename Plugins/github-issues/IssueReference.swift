import GitHubAPI

/// An issue as a text names it: a link, or a number, with or without a # and the repository before it.
/// Whether there is one, and whether it is a pull request, only GitHub knows.
struct IssueReference: Equatable {
    var repository: GitHubRepository
    var number: Int

    /// Nil when it names none, and for a number alone without a repository to look in.
    init?(_ text: String, in repository: GitHubRepository?) {
        let link = /https?:\/\/(?:www\.)?github\.com\/([a-z0-9-]+)\/([a-z0-9_.-]+)\/issues\/([0-9]{1,9})(?:[\/?#].*)?/
        let short = /(?:([a-z0-9-]+)\/([a-z0-9_.-]+))?#([0-9]{1,9})/
        if let match = text.wholeMatch(of: link.ignoresCase()), let number = Int(match.3) {
            self.init(GitHubRepository(owner: String(match.1), name: String(match.2)), number)
        } else if let match = text.wholeMatch(of: short.ignoresCase()), let number = Int(match.3) {
            let named = match.1.flatMap { owner in
                match.2.map { GitHubRepository(owner: String(owner), name: String($0)) }
            }
            guard let repository = named ?? repository else { return nil }
            self.init(repository, number)
        } else if let repository, text.wholeMatch(of: /[0-9]{1,9}/) != nil, let number = Int(text) {
            self.init(repository, number)
        } else {
            return nil
        }
    }

    private init?(_ repository: GitHubRepository, _ number: Int) {
        guard number > 0 else { return nil }
        self.repository = repository
        self.number = number
    }
}
