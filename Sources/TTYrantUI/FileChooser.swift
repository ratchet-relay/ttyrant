import AppKit

/// Asks for the file or directory a form's field is to name.
@MainActor
enum FileChooser {
    /// Starts in the folder of `path`, which may be a placeholder such as
    /// "such as ~/.ssh/id_ed25519", or in the home folder when that is not there. The answer has the home folder as `~`; nil when canceled.
    static func choose(_ label: String, startingAt path: String) -> String? {
        let panel = NSOpenPanel()
        panel.message = "Choose the \(label.lowercased())."
        panel.prompt = "Choose"
        // Keys and certificates live in folders such as ~/.ssh.
        panel.showsHiddenFiles = true
        let path = (path.replacingOccurrences(of: "such as ", with: "") as NSString).expandingTildeInPath
        let folder = path.hasPrefix("/") ? (path as NSString).deletingLastPathComponent : NSHomeDirectory()
        panel.directoryURL = URL(
            fileURLWithPath: FileManager.default.fileExists(atPath: folder) ? folder : NSHomeDirectory(),
            isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return (url.path as NSString).abbreviatingWithTildeInPath
    }

    /// Asks for a directory, starting in `directory`. The answer is its full path; nil when canceled.
    static func chooseDirectory(_ message: String, startingIn directory: String) -> String? {
        let panel = directoryPanel(message, startingIn: directory)
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }

    /// The panel for one directory: files show in it, but cannot be chosen.
    static func directoryPanel(_ message: String, startingIn directory: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        return panel
    }
}
