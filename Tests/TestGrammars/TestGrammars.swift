import Foundation

/// Grammars for the tests. No grammar comes with the app: languages other
/// than SQL and bash are to come with plugins.
public enum TestGrammars {
    /// The C grammar of VS Code (MIT, Microsoft), as tm-grammars 1.32.3 has
    /// it; see THIRD_PARTY_NOTICES.md.
    public static let c: Data = {
        guard let url = Bundle.module.url(forResource: "c", withExtension: "json"), let data = try? Data(contentsOf: url) else {
            fatalError("The C grammar is not with the tests")
        }
        return data
    }()
}
