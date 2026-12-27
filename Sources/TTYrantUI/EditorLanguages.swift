import AppKit
import TTYrantKit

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

    /// A language as the settings show it.
    struct Listed: Equatable {
        var id: String
        var name: String
    }

    /// The languages there are, in the order they were registered.
    private(set) var listed: [Listed] = []

    /// Posted by a registry whose `indents` are others, for the editors that are open.
    static let indentsChanged = Notification.Name("com.ttyrant.EditorLanguages.indentsChanged")

    /// How each language indents, by its id, from the settings. A language
    /// that is not in here has the standard.
    var indents: [String: CodeIndent] = [:] {
        didSet { if indents != oldValue { NotificationCenter.default.post(name: Self.indentsChanged, object: self) } }
    }

    func indent(of id: String) -> CodeIndent { indents[id] ?? .standard }

    /// `make` is called for every editor, which has its language to itself.
    /// `name` is what the settings call it; without one that is its id.
    func register<Context>(
        _ key: LanguageKey<Context>, name: String? = nil, _ make: @escaping @MainActor (Context) -> EditorLanguage
    ) {
        makers[key.id] = Maker(make)
        listed.removeAll { $0.id == key.id }
        listed.append(Listed(id: key.id, name: name ?? key.id))
    }

    /// A language that is given nothing, such as one that only colors. Every
    /// editor has the same one, so it keeps nothing for one editor.
    func register(_ language: EditorLanguage, name: String? = nil) {
        register(LanguageKey<Void>(language.id), name: name) { language }
    }

    /// Nil when it is not registered, or with something else to be given.
    /// It indents as the settings say now, whenever it is asked.
    func language<Context>(_ key: LanguageKey<Context>, _ context: Context) -> EditorLanguage? {
        guard var language = (makers[key.id] as? Maker<Context>)?.make(context) else { return nil }
        let id = language.id
        language.indent = { [weak self] in self?.indent(of: id) ?? .standard }
        return language
    }

    func language(_ id: String) -> EditorLanguage? { language(LanguageKey<Void>(id), ()) }
}
