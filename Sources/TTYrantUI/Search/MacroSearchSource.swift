import TTYrantKit

/// The saved macros, by name, and by script or by connection and query.
@MainActor
final class MacroSearchSource: SearchSource {
    private let macros: [(macro: Macro, connection: String?)]
    private let run: @MainActor (String) -> Void

    init(store: MacroStore, connections: ConnectionStore, run: @escaping @MainActor (String) -> Void) {
        macros = store.saved.sorted.map { macro in
            (macro, macro.query.map { connections.saved.connection($0.connection)?.name ?? "A connection that is gone" })
        }
        self.run = run
    }

    func results(for query: SearchQuery) -> [SearchResult] {
        macros.compactMap { macro, connection in
            let detail = connection ?? macro.summary
            let names = [macro.name, detail] + [macro.text]
            guard let score = query.isEmpty ? SearchScore(.name) : query.score(names: names) else { return nil }
            return SearchResult(
                id: "macro:" + macro.id, title: macro.name, detail: detail, score: score, icon: .play, kind: "Macro"
            ) { [run] in run(macro.id) }
        }
    }
}
