import Foundation
import TTYrantKit

/// Keeps the shell integration on disk and its socket open for as long as the
/// app runs: its folder may be deleted meanwhile, by a reinstall for one.
@MainActor
final class IntegrationKeeper {
    private let integration: ShellIntegration
    private let listen: () throws -> Void
    /// What could not be put in place at the last look, to show the user.
    private(set) var problem: String?

    /// `listen` opens the socket when it is not open or its file is gone.
    init(integration: ShellIntegration, listen: @escaping () throws -> Void) {
        self.integration = integration
        self.listen = listen
    }

    /// Writes this build's scripts and opens the socket, at launch.
    func start() { keep(integration.install) }

    /// Puts back what is missing. Costs a few file lookups when nothing is.
    func check() { keep(integration.restore) }

    private func keep(_ write: () throws -> Void) {
        var problems: [String] = []
        do { try write() } catch {
            problems.append("The shell integration could not be written: \(error.localizedDescription)")
        }
        do { try listen() } catch {
            problems.append("TTYrant could not listen for Claude's reports: \(error.localizedDescription)")
        }
        let found = problems.isEmpty ? nil : problems.joined(separator: "\n\n")
        if let found, found != problem { NSLog("%@", found) }
        problem = found
    }
}
