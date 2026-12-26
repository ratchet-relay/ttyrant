import AppKit
import DatabaseDriver
import TTYrantKit

// MARK: What SQL offers, as an editor shows it

extension CodeCompletions {
    init(_ completion: SQLCompletion) {
        self.init(range: completion.range, typed: completion.typed, items: completion.items.map(Item.init))
    }
}

extension CodeCompletions.Item {
    init(_ item: SQLCompletion.Item) {
        self.init(title: item.title, detail: item.detail, text: item.text, caretFromEnd: item.caretFromEnd)
        switch item.kind {
        case .keyword: color = .keyword
        case .type: color = .typeName
        case .function: icon = CodeIcon(CatalogIcon.style(CatalogNode(name: "", kind: "function")))
        case .object(let node): icon = CodeIcon(CatalogIcon.style(node))
        }
    }
}

extension CodeIcon {
    /// As the Connections panel draws it.
    init(_ style: CatalogIcon.Style) { self.init(icon: style.icon, tint: .color(style.color)) }
}

extension CodeHint {
    init(_ hint: SQLParameterHint) {
        let current = hint.current
        self.init(
            open: hint.open,
            forms: hint.overloads.map { overload in
                Form(
                    name: overload.routine.name, parameters: (overload.routine.parameters ?? []).map(SQLParameterHint.text),
                    current: overload.current, fits: overload.fits)
            },
            current: Current(parameter: current.parameter, place: current.place))
    }
}
