import Foundation
import Testing
@testable import TerminalEngine

struct SSHDestinationTests {
    private func host(_ line: String) -> String? {
        SSHDestination.host(arguments: line.split(separator: " ").map(String.init))
    }

    @Test func theDestinationIsTheFirstArgumentThatIsNotAnOption() {
        #expect(host("ssh prod-db-1") == "prod-db-1")
        #expect(host("ssh prod-db-1 uptime -v") == "prod-db-1")
        #expect(host("ssh -v -A prod-db-1") == "prod-db-1")
        #expect(host("ssh -vA prod-db-1") == "prod-db-1")
        #expect(host("ssh -- prod-db-1") == "prod-db-1")
    }

    @Test func optionsThatTakeAValueSkipIt() {
        #expect(host("ssh -p 2222 prod-db-1") == "prod-db-1")
        #expect(host("ssh -p2222 prod-db-1") == "prod-db-1")
        #expect(host("ssh -i ~/.ssh/key -l admin -J bastion prod-db-1") == "prod-db-1")
        #expect(host("ssh -o StrictHostKeyChecking=no prod-db-1") == "prod-db-1")
        #expect(host("ssh -vL 8080:localhost:80 prod-db-1") == "prod-db-1")
        #expect(host("ssh -Lv prod-db-1") == "prod-db-1")  // `v` is -L's value, attached
    }

    @Test func theUserAndTheURIsPartsAreDropped() {
        #expect(host("ssh admin@prod-db-1") == "prod-db-1")
        #expect(host("ssh ssh://admin@prod-db-1:2222") == "prod-db-1")
        #expect(host("ssh ssh://prod-db-1") == "prod-db-1")
        #expect(host("ssh ssh://admin@[::1]:2222") == "::1")
        #expect(host("ssh a@b@prod-db-1") == "prod-db-1")
    }

    @Test func withNoHostThereIsNone() {
        #expect(host("ssh") == nil)
        #expect(host("ssh -v") == nil)
        #expect(host("ssh -p") == nil)
        #expect(host("ssh --") == nil)
        #expect(host("ssh admin@") == nil)
    }

    @Test func aProcesssArgumentsAreReadFromTheKernel() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5", "prod db"]
        try process.run()
        defer { process.terminate() }
        // The kernel has no arguments to give until the child has started
        // the program, which a busy machine can take a while to do.
        var arguments = PTYProcess.arguments(of: process.processIdentifier)
        let deadline = Date().addingTimeInterval(2)
        while arguments == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            arguments = PTYProcess.arguments(of: process.processIdentifier)
        }
        #expect(arguments == ["/bin/sleep", "5", "prod db"])
    }
}
