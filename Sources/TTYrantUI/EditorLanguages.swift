import AppKit

/// The name a language registers under, with the type of what an editor of
/// it is given, such as the names in a database.
struct LanguageKey<Context> {
    let id: String

    init(_ id: String) { self.id = id }
}

/// The languages an editor can be given. One that is not here leaves the text plain.
@MainActor
final class EditorLanguages {
    private final class Maker<Context> {
        let make: @MainActor (Context) -> EditorLanguage

        init(_ make: @escaping @MainActor (Context) -> EditorLanguage) { self.make = make }
    }

    private var makers: [String: AnyObject] = [:]

    /// `make` is called for every editor, which has its language to itself.
    func register<Context>(_ key: LanguageKey<Context>, _ make: @escaping @MainActor (Context) -> EditorLanguage) {
        makers[key.id] = Maker(make)
    }

    /// A language that is given nothing, such as one that only colors. Every
    /// editor has the same one, so it keeps nothing for one editor.
    func register(_ language: EditorLanguage) {
        register(LanguageKey<Void>(language.id)) { language }
    }

    /// Nil when it is not registered, or with something else to be given.
    func language<Context>(_ key: LanguageKey<Context>, _ context: Context) -> EditorLanguage? {
        (makers[key.id] as? Maker<Context>)?.make(context)
    }

    func language(_ id: String) -> EditorLanguage? { language(LanguageKey<Void>(id), ()) }
}
