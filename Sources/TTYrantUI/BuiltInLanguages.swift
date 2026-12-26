import AppKit

extension EditorLanguages {
    /// The languages the app comes with.
    static let standard: EditorLanguages = {
        let languages = EditorLanguages()
        languages.register(.sql) { .sql($0) }
        languages.register(.bash) { .bash($0) }
        return languages
    }()
}
