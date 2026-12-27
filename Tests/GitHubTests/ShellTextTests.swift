import Testing
@testable import github

/// What a session's commands and what they print say of pull requests.
@Suite struct ShellTextTests {
    @Test func findsTheURLsInText() {
        let text = """
            https://github.com/ratchet-relay/ratchet-sdk-java/pull/80
            again https://github.com/ratchet-relay/ratchet-sdk-java/pull/80, and https://github.com/o/r.js/pull/7.
            not https://github.com/o/r/pull/new/branch nor https://github.com/o/r/issues/3
            """
        #expect(PullRequestURL.all(in: text) == [
            "https://github.com/ratchet-relay/ratchet-sdk-java/pull/80", "https://github.com/o/r.js/pull/7",
        ])
    }

    /// A command that only names `gh pr create` opened nothing, whatever
    /// pull requests it prints.
    @Test func onlyACommandThatRunsGhPrCreateOpensOne() {
        let runs = [
            "gh pr create --fill",
            "cd repo && git push -q -u origin HEAD && gh pr create --base main",
            "git push; gh pr create",
            "URL=$(gh pr create --fill)\necho \"$URL\"",
            "echo \"opened $(gh pr create --fill)\"",
            "GH_TOKEN=\"$T\" /opt/homebrew/bin/gh pr create",
            "gh -R o/r pr create --title 'x'",
            "gh pr \\\n  create --fill",
            "if true; then gh pr create; fi",
            "(cd repo && gh pr create)",
            "timeout 60 gh pr new --fill",
            "git commit -qam \"Don't stop\" && gh pr create --body \"$(cat <<'EOF'\nIt's \"done\"\nEOF\n)\"",
            "cat > pr.md <<'E'\nDon't (yet\nE\ngh pr create --body-file pr.md",
            "# open it\ngh pr create",
        ]
        for command in runs {
            #expect(ShellText.opensPullRequest(command), "\(command)")
            #expect(ShellText.changesPullRequest(command), "\(command)")
        }
        let names = [
            "git log -3 -S'gh pr create' -- Agent.swift",
            "grep -rn \"gh pr create\" Sources",
            "echo gh pr create",
            "python3 - <<'E'\nif 'x' in l:\n  gh pr create\nE",
            "python3 - \"$T\" <<'E'\nfor c in l:\ngh pr create\nE\ngh pr list",
            "ls # then\nls # && gh pr create",
            "gh pr view 84",
            "gh pr list --search create",
            "gh issue create",
            "git commit -m \"Run it\ngh pr create\"",
        ]
        for command in names { #expect(!ShellText.opensPullRequest(command), "\(command)") }
    }

    @Test func aPushOrAChangeToAPullRequestIsToldFromReading() {
        for command in [
            "git push", "git -C ../tree push -u origin HEAD", "git add . && git commit -m 'x' && git push --force-with-lease",
            "gh pr merge 7 --squash", "gh pr ready", "GIT_TRACE=1 git push",
        ] { #expect(ShellText.changesPullRequest(command), "\(command)") }
        for command in [
            "git status", "git stash push", "git log --grep push", "echo 'git push'", "gh pr view 7", "gh pr checks --watch",
            "git commit -m \"then git push\"", "docker push x",
        ] { #expect(!ShellText.changesPullRequest(command), "\(command)") }
    }
}
