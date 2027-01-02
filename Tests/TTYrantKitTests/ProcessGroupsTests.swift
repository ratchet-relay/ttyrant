import Darwin
import Foundation
import Testing

@testable import TTYrantKit

struct ProcessGroupsTests {
    private static let app: pid_t = 10

    private func process(
        _ pid: pid_t, under parent: pid_t, _ name: String = "node", session: String? = nil, claude: pid_t? = nil, pane: String? = nil,
        bundle: String? = "com.ttyrant.TTYrant", root: String = "/ours", cpu: Double? = 1
    ) -> RunningProcess {
        let origin = session == nil && pane == nil
            ? nil : ProcessOrigin(sessionID: session, claude: claude, paneID: pane, bundleID: bundle, root: root)
        return RunningProcess(
            id: ProcessIdentity(pid: pid, seconds: UInt64(pid)), parent: parent, name: name, origin: origin, cpu: cpu, memory: 100)
    }

    private func groups(_ processes: [RunningProcess], _ terminals: [ProcessTerminal]) -> [ProcessGroup] {
        ProcessGroup.groups(of: [process(Self.app, under: 1, "TTYrant")] + processes, terminals: terminals, app: Self.app, root: "/ours")
    }

    private func pids(_ group: ProcessGroup?) -> Set<pid_t> {
        func all(_ node: ProcessNode) -> [pid_t] { [node.process.pid] + node.children.flatMap(all) }
        return Set(group?.roots.flatMap(all) ?? [])
    }

    private let terminal = ProcessTerminal(paneID: "A", shell: 20, sessionID: "now")

    @Test func aSessionsTreeIsUnderItsTerminalWithWhatHidesItsEnvironment() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"), process(22, under: 21, "zsh"),
                process(23, under: 22, session: "now", pane: "A"), process(99, under: 1, "Mail"),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A")])
        #expect(pids(found.first) == [20, 21, 22, 23])
        #expect(found.first?.roots.count == 1)
        #expect(found.first?.count == 4 && found.first?.cpu == 4 && found.first?.memory == 400)
    }

    @Test func whatAnEarlierSessionLeftIsNotTheOneThereNow() {
        let found = groups(
            [process(20, under: Self.app, "zsh"), process(30, under: 1, "mysqld", session: "before", pane: "A")], [terminal])
        #expect(found.map(\.id) == [.terminal("A"), .endedSession("before")])
        #expect(pids(found.last) == [30])
    }

    @Test func anEarlierSessionsIsToldApartInTheTreeToo() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"),
                process(22, under: 21, session: "before", pane: "A"), process(23, under: 22, "sleep"),
            ], [ProcessTerminal(paneID: "A", shell: 20, sessionID: "now", earlierSessions: ["before"])])
        #expect(pids(found.first) == [20, 21])
        #expect(pids(found.last) == [22, 23])
    }

    @Test func aSessionInsideASessionIsNotTakenForEnded() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"),
                process(22, under: 21, "claude", session: "now", pane: "A"), process(23, under: 22, "swift-build", session: "nested"),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A")])
        #expect(pids(found.first) == [20, 21, 22, 23])
    }

    @Test func whatASessionInsideASessionHasInTheBackgroundIsNotLeftRunning() {
        let orphans = [process(33, under: 1, "mysqld", session: "nested", claude: 22), process(34, under: 33, "sleep")]
        let outer = [process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A")]
        let working = groups(outer + [process(22, under: 21, "claude", session: "now", claude: 21)] + orphans, [terminal])
        #expect(working.map(\.id) == [.terminal("A")])
        #expect(pids(working.first) == [20, 21, 22, 33, 34])

        let over = groups(outer + orphans, [terminal])
        #expect(over.map(\.id) == [.terminal("A"), .endedSession("nested")])
        #expect(pids(over.last) == [33, 34])
    }

    @Test func aSessionInsideAnEndedOneKeepsWhatItStartedWithIt() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(22, under: 1, "claude", session: "before", claude: 19),
                process(33, under: 1, "mysqld", session: "nested", claude: 22),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A"), .endedSession("before")])
        #expect(pids(found.last) == [22, 33])
    }

    @Test func aLaterProcessWithTheNumberOfAnEndedClaudeIsNotIt() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"),
                process(50, under: 21, "node", session: "now", claude: 21), process(33, under: 1, "mysqld", session: "nested", claude: 50),
            ], [terminal])
        #expect(pids(found.first) == [20, 21, 50])
        #expect(found.last?.id == .endedSession("nested") && pids(found.last) == [33])
    }

    @Test func aClaudeThatWentOnToAnotherSessionDoesNotKeepTheLastOnes() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"),
                process(33, under: 1, "mysqld", session: "before", claude: 21, pane: "A"),
            ], [terminal])
        #expect(pids(found.first) == [20, 21])
        #expect(found.last?.id == .endedSession("before") && pids(found.last) == [33])
    }

    @Test func aNestedClaudeThatWentOnKeepsOnlyWhatItsNewSessionStarted() {
        let running = [
            process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A"),
            process(27, under: 21, "claude", session: "now", claude: 21), process(33, under: 1, "mysqld", session: "nested1", claude: 27),
        ]
        // Nothing tells of the new session before it runs something.
        #expect(pids(groups(running, [terminal]).first) == [20, 21, 27, 33])

        // What the earlier session left starts more, later than all of the new one's.
        let found = groups(
            running + [
                process(40, under: 1, "node", session: "nested2", claude: 27), process(45, under: 33, "mysqld", session: "nested1", claude: 27),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A"), .endedSession("nested1")])
        #expect(pids(found.first) == [20, 21, 27, 40])
        #expect(pids(found.last) == [33, 45])
    }

    @Test func aClaudeThatDoesNotReportKeepsWhatItStarted() {
        let found = groups(
            [
                process(40, under: Self.app, "zsh"), process(41, under: 40, "claude", pane: "B"),
                process(42, under: 41, "node", session: "unknown", pane: "B"), process(43, under: 1, "mysqld", session: "unknown", pane: "B"),
            ], [ProcessTerminal(paneID: "B", shell: 40)])
        #expect(found.map(\.id) == [.terminal("B")])
        #expect(pids(found.first) == [40, 41, 42, 43])
    }

    @Test func aTerminalBusyWithAProgramOfRootsIsNotIdle() {
        let found = groups([process(40, under: Self.app, "zsh")], [ProcessTerminal(paneID: "B", shell: 40, isBusy: true)])
        #expect(found.map(\.id) == [.terminal("B")])
    }

    @Test func aProgramThatSetItsTitleKeepsItsOrigin() throws {
        let read = try #require(ProcessArguments(layout(2, ["dev-server", "", "", "", "", "TTYRANT_PANE_ID=A", "", "TTYRANT_PANE_ID=after"])))
        #expect(read.origin == ProcessOrigin(paneID: "A"))
    }

    @Test func aSessionsOrphanIsUnderTheTerminalItIsInNow() {
        let found = groups([process(20, under: Self.app, "zsh"), process(30, under: 1, session: "now", pane: "gone")], [terminal])
        #expect(pids(found.first) == [20, 30])
        #expect(found.first?.roots.count == 2)
    }

    @Test func aPlainShellsOrphanIsItsTerminals() {
        let plain = ProcessTerminal(paneID: "B", shell: 40)
        let found = groups([process(40, under: Self.app, "zsh"), process(41, under: 1, pane: "B"), process(42, under: 1, pane: "C")], [plain])
        #expect(found.map(\.id) == [.terminal("B"), .closedTerminal("C")])
        #expect(pids(found.first) == [40, 41])
    }

    @Test func anOpenedAppIsNotItsOpeners() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"),
                process(50, under: 1, "Figma", session: "now", pane: "A", bundle: "com.figma.Desktop"),
                process(51, under: 50, "Figma Helper", session: "now", pane: "A", bundle: "com.figma.Desktop"),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A"), .app("com.figma.Desktop")])
        #expect(pids(found.last) == [50, 51])
    }

    @Test func dockerIsThereWithItsMachineOnlyWhenOpenedFromHere() {
        var machine = process(80, under: 1, "com.apple.Virtualization.VirtualMachine", cpu: 230)
        machine.isDockerMachine = true
        func found(_ docker: RunningProcess) -> [ProcessGroup] {
            groups([process(20, under: Self.app, "zsh"), docker, machine], [terminal])
        }
        let ours = found(process(50, under: 1, "com.docker.backend", session: "before", pane: "A", bundle: ProcessOrigin.docker))
        #expect(ours.map(\.id) == [.terminal("A"), .app(ProcessOrigin.docker)])
        #expect(pids(ours.last) == [50, 80] && ours.last?.cpu == 231)
        #expect(found(process(50, under: 1, "com.docker.backend")).map(\.id) == [.terminal("A")])
        let theirs = process(50, under: 1, "com.docker.backend", session: "s", pane: "Z", bundle: ProcessOrigin.docker, root: "/other")
        #expect(found(theirs).map(\.id) == [.terminal("A")])
    }

    @Test func anotherTTYrantKeepsItsOwn() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(60, under: 1, "TTYrant"), process(61, under: 60, "zsh"),
                process(62, under: 61, "claude", pane: "Z", root: "/other"),
                process(63, under: 62, session: "theirs", pane: "Z", root: "/other"),
                process(64, under: 1, "mysqld", session: "theirs", pane: "Z", root: "/other"),
                process(65, under: 1, "gpg-agent", pane: "Z", root: "/other"),
                process(66, under: 1, "Figma", pane: "Z", bundle: "com.figma.Desktop", root: "/other"),
            ], [terminal])
        #expect(found.map(\.id) == [.terminal("A")])
    }

    @Test func shellsThatOnlyWaitAreInOneGroup() {
        let found = groups(
            [
                process(20, under: Self.app, "zsh"), process(40, under: Self.app, "zsh"), process(41, under: Self.app, "zsh"),
                process(42, under: Self.app, "zsh"), process(43, under: 42, "node", pane: "D"),
            ],
            [terminal, ProcessTerminal(paneID: "B", shell: 40), ProcessTerminal(paneID: "C", shell: 41), ProcessTerminal(paneID: "D", shell: 42)])
        #expect(found.map(\.id) == [.terminal("A"), .terminal("D"), .idleTerminals])
        #expect(pids(found.last) == [40, 41])
    }

    @Test func aCircleOfParentsEnds() {
        let found = groups([process(70, under: 71), process(71, under: 70)], [terminal])
        #expect(found.isEmpty)
    }

    @Test func cpuIsUnknownUntilSeenTwice() {
        #expect(groups([process(20, under: Self.app, cpu: nil)], [terminal]).first?.cpu == nil)
    }

    private func layout(_ count: Int32, _ strings: [String]) -> ArraySlice<UInt8> {
        var bytes = withUnsafeBytes(of: count) { Array($0) } + Array("/bin/x".utf8) + [0, 0, 0]
        for string in strings { bytes += Array(string.utf8) + [0] }
        return bytes[...]
    }

    @Test func theOriginIsReadFromTheEnvironmentAndNotFromTheArguments() throws {
        let read = try #require(ProcessArguments(layout(3, [
            "x", "", "TTYRANT_PANE_ID=argument", "SECRET=1", "TTYRANT_PANE_ID=A", "CLAUDE_CODE_SESSION_ID=s", "CLAUDE_PID=7", "TTYRANT_SHELL_DIR=/ours", "",
            "TTYRANT_PANE_ID=after",
        ])))
        #expect(read.arguments == ["x", "", "TTYRANT_PANE_ID=argument"])
        #expect(read.origin == ProcessOrigin(sessionID: "s", claude: 7, paneID: "A", root: "/ours"))
        #expect(try #require(ProcessArguments(layout(1, ["x", "SECRET=1"]))).origin == nil)
        #expect(ProcessArguments(layout(3, ["x"])) == nil)
        #expect(ProcessArguments([1, 0]) == nil)
    }

    @Test func aNameIsTheProgramsOwn() {
        #expect(ProcessSampler.shownName("2.1.358", "claude") == "claude")
        #expect(ProcessSampler.shownName("zsh", "-/bin/zsh") == "zsh")
        #expect(ProcessSampler.shownName("postgres", "postgres: writer") == "postgres")
        #expect(ProcessSampler.shownName("x", nil) == "x")
    }

    @Test func aScriptIsNamedAndNothingElseOfTheArguments() {
        #expect(ProcessSampler.script("node", ["node", "--inspect", "/web/server.js", "--token=x"]) == "server.js")
        #expect(ProcessSampler.script("python3.13", ["python3.13", "-m", "http.server", "8765"]) == "http.server")
        #expect(ProcessSampler.script("python3", ["python3", "-c", "print('secret')"]) == nil)
        #expect(ProcessSampler.script("mysql", ["mysql", "secret"]) == nil)
        #expect(ProcessSampler.script("node", ["node"]) == nil)
    }

    @Test func theSamplerSeesThisProcessAtWork() throws {
        let sampler = ProcessSampler()
        let me = try #require(ProcessIdentity(getpid()))
        let start = ContinuousClock.now
        let first = try #require(sampler.sample().first { $0.id == me })
        #expect(first.cpu == nil && first.memory > 0 && first.parent == getppid())
        // Work done, not time passed: a busy machine gives this process only a part of a core.
        let used = 200_000_000.0
        let before = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        while Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - before) < used {}
        let cpu = try #require(sampler.sample().first { $0.id == me }?.cpu)
        // The least it can be, as the samples were taken within this time. Half of it
        // leaves room for the clocks; ticks taken for nanoseconds give a 40th.
        let least = used / (start.duration(to: .now) / .nanoseconds(1)) * 100
        #expect(cpu > least / 2)
        #expect(ProcessSampler.command(of: me)?.isEmpty == false)
    }
}
