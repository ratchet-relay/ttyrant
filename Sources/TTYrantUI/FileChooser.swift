import AppKit

/// Asks for the file a form's field is to name.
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
}
