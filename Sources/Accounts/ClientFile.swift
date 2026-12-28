import Foundation

/// The file in the GitHub plugin's folder with the client secret of TTYrant's
/// OAuth app, from `Tools/write-github-client.sh`. The app reads it only
/// until the sign-in is the plugin's.
struct ClientFile: Decodable {
    static let name = "client.json"

    var secret: String

    /// Empty when there is no such file or it cannot be read: that build
    /// cannot sign anybody in.
    static func secret(in folder: URL) -> String {
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else { return "" }
        return (try? JSONDecoder().decode(ClientFile.self, from: data))?.secret ?? ""
    }
}
