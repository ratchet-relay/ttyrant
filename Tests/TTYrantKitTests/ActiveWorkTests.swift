import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ActiveWorkTests {
    private func agent(_ state: Agent.State, tasks: Int = 0, question: String? = nil) -> Agent {
        var agent = Agent(paneID: "p", since: Date(timeIntervalSince1970: 0))
        agent.state = state
        agent.question = question
        agent.tasks = (0..<tasks).map { Agent.BackgroundTask(id: "\($0)", kind: "shell", description: nil) }
        return agent
    }

    private func claude(_ agent: Agent?) -> ActiveWork? {
        .terminal(program: "claude", isClaude: true, agent: agent, tab: "Issue 334")
    }

    @Test func aClaudeWaitingForAPromptIsNotActive() {
        #expect(claude(agent(.idle)) == nil)
        #expect(claude(agent(.done)) == nil)
    }

    @Test func aClaudeWithSomethingToLoseIsActive() {
        #expect(claude(agent(.working)) == .claude(.working, tab: "Issue 334"))
        #expect(claude(agent(.blocked)) == .claude(.awaitingPermission, tab: "Issue 334"))
        #expect(claude(agent(.blocked, question: "Which?")) == .claude(.awaitingAnswer, tab: "Issue 334"))
        #expect(claude(agent(.done, tasks: 2)) == .claude(.backgroundTasks(2), tab: "Issue 334"))
        #expect(claude(nil) == .claude(.unknown, tab: "Issue 334"))
    }

    /// An agent left over in the pane says nothing of another program.
    @Test func anyOtherProgramIsActive() {
        let work = ActiveWork.terminal(program: "make", isClaude: false, agent: agent(.done), tab: "ttyrant")
        #expect(work == .command("make", tab: "ttyrant"))
    }

    @Test func nothingActiveAsksNothing() {
        #expect(ActiveWork.warning([]) == nil)
    }

    @Test(arguments: [
        (.claude(.working, tab: "a"), "Claude is working in “a”."),
        (.claude(.awaitingPermission, tab: "a"), "Claude is waiting for permission in “a”."),
        (.claude(.awaitingAnswer, tab: "a"), "Claude is waiting for your answer in “a”."),
        (.claude(.backgroundTasks(1), tab: "a"), "Claude has a background task in “a”."),
        (.claude(.backgroundTasks(2), tab: "a"), "Claude has 2 background tasks in “a”."),
        (.claude(.unknown, tab: nil), "Claude is running."),
        (.command("make", tab: "a"), "make is running in “a”."),
        (.command(nil, tab: "a"), "A command is running in “a”."),
        (.query, "A query is running."),
        (.transaction(tab: "a"), "A transaction is open in “a”. Changes that are not committed will be lost."),
    ] as [(ActiveWork, String)])
    func oneThingIsNamed(work: ActiveWork, sentence: String) {
        #expect(ActiveWork.warning([work]) == sentence)
    }

    @Test func moreAreCounted() {
        let working = ActiveWork.claude(.working, tab: "a"), make = ActiveWork.command("make", tab: "b")
        #expect(ActiveWork.warning([working, working, working]) == "3 Claude sessions are working.")
        #expect(ActiveWork.warning([working, .claude(.awaitingPermission, tab: "b")]) == "2 Claude sessions are active.")
        #expect(ActiveWork.warning([make, make]) == "2 commands are running.")
        #expect(ActiveWork.warning([.query, .query]) == "2 queries are running.")
        #expect(ActiveWork.warning([make, .query]) == "Still active: 1 command and 1 query.")
        #expect(
            ActiveWork.warning([.query, working, make, working, working])
                == "Still active: 3 Claude sessions, 1 command and 1 query.")
    }

    /// What is lost with them is said whatever else is active.
    @Test func openTransactionsAreSaidAfterWhatRuns() {
        let open = ActiveWork.transaction(tab: "a")
        #expect(
            ActiveWork.warning([open, .transaction(tab: "b")])
                == "2 transactions are open. Changes that are not committed will be lost.")
        #expect(
            ActiveWork.warning([open, .query])
                == "A query is running. A transaction is open in “a”. Changes that are not committed will be lost.")
        #expect(
            ActiveWork.warning([open], unappliedDesigns: ["users"])
                == "A transaction is open in “a”. Changes that are not committed will be lost. Unapplied changes to “users” will be lost.")
    }

    @Test func unappliedDesignsAreLost() {
        #expect(
            ActiveWork.warning([], unappliedDesigns: ["users"])
                == "Changes to “users” haven't been applied and will be lost.")
        #expect(ActiveWork.warning([], unappliedDesigns: ["a", "b"]) == "Unapplied changes to 2 tables or functions will be lost.")
        #expect(
            ActiveWork.warning([.query], unappliedDesigns: ["users"])
                == "A query is running. Unapplied changes to “users” will be lost.")
        #expect(
            ActiveWork.warning([], uncertain: ["users"])
                == "Changes to “users” may be saved already. Any that are not will be lost.")
    }
}
