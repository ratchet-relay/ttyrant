import Foundation

/// What the call at the cursor takes, in any language: what the strip by the
/// call shows.
struct CodeHint: Equatable {
    /// One way to call it.
    struct Form: Equatable {
        var name: String
        /// Each as it is shown, such as `customer uuid`.
        var parameters: [String]
        /// The argument being written, by its place in the list.
        var current: Int?
        /// Whether it takes what is written so far.
        var fits = true
    }

    /// The argument being written alone, for where there is no room for more.
    struct Current: Equatable {
        /// Such as `offset integer`.
        var parameter: String?
        /// Such as `3 of 3`.
        var place: String
    }

    /// Where the call's opening parenthesis is, in UTF-16 units.
    var open: Int
    /// Those that fit first.
    var forms: [Form]
    var current: Current
}
