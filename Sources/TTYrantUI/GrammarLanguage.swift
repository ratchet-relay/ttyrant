import Foundation
import GrammarSyntax
import os

extension EditorLanguages {
    /// Registers a language that is read with a TextMate grammar, which
    /// colors it and does nothing more. A grammar that cannot be used is not
    /// registered: text in that language stays plain, and the log says why.
    @discardableResult
    func register(grammar json: Data, as id: String, name: String? = nil) -> Bool {
        do {
            register(EditorLanguage(id: id, syntax: .byLine(try GrammarSyntax(json: json))), name: name)
            return true
        } catch {
            Logger(subsystem: "com.ttyrant.TTYrant", category: "grammars")
                .error("The grammar of \(id, privacy: .public) is not used: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
