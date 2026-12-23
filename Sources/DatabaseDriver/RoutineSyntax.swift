import Foundation

/// What a `CREATE FUNCTION` or `CREATE PROCEDURE` statement says before its
/// body, as fields beside the statement show it.
public struct RoutineHeader: Equatable, Sendable {
    public struct Argument: Equatable, Identifiable, Sendable {
        /// Tells the rows of a list apart; no part of what it says.
        public var id = UUID()
        /// Such as `OUT`; nil where none is written, which means `IN`.
        public var mode: String?
        public var name: String
        public var type: String
        /// SQL; empty for none.
        public var defaultValue: String

        public init(mode: String? = nil, name: String, type: String, defaultValue: String = "") {
            self.mode = mode
            self.name = name
            self.type = type
            self.defaultValue = defaultValue
        }

        public static func == (one: Argument, other: Argument) -> Bool {
            one.mode == other.mode && one.name == other.name && one.type == other.type
                && one.defaultValue == other.defaultValue
        }
    }

    public var kind: CatalogObject.Kind
    public var name: String
    public var arguments: [Argument]
    /// A type as SQL; empty where the statement names none.
    public var returns: String
    public var returnsSet: Bool
    /// Empty where the statement names none.
    public var language: String
    /// For each of `RoutineSyntax.options`, the place of its choice.
    public var options: [Int]

    public init(
        kind: CatalogObject.Kind, name: String, arguments: [Argument] = [], returns: String = "", returnsSet: Bool = false,
        language: String = "", options: [Int] = []
    ) {
        self.kind = kind
        self.name = name
        self.arguments = arguments
        self.returns = returns
        self.returnsSet = returnsSet
        self.language = language
        self.options = options
    }
}

/// How a database writes what comes before the body of a function or a
/// procedure. Its words are in upper case.
public struct RoutineSyntax: Equatable, Sendable {
    /// Something that is one of a few, each written as words of its own.
    public struct Option: Equatable, Sendable {
        public struct Choice: Equatable, Sendable {
            public var label: String
            /// The ways to write it. The first is the one that gets written.
            public var spellings: [String]

            public init(_ label: String, _ spellings: String...) {
                self.label = label
                self.spellings = spellings
            }
        }

        public var label: String
        /// The first is what holds where nothing is written.
        public var choices: [Choice]
        public var isForFunctionsOnly: Bool

        public init(_ label: String, isForFunctionsOnly: Bool = false, _ choices: [Choice]) {
            self.label = label
            self.choices = choices
            self.isForFunctionsOnly = isForFunctionsOnly
        }
    }

    /// The modes an argument can have, `IN` first. Empty where it has none.
    public var functionModes: [String]
    public var procedureModes: [String]
    /// Whether an argument can be a type alone.
    public var argumentNamesAreOptional: Bool
    public var hasDefaults: Bool
    public var returnsSets: Bool
    /// The usual ones, as others can be installed. Empty where there is no choice.
    public var languages: [String]
    /// Types only a function can return, such as `void`.
    public var returnTypes: [String]
    /// The type a new argument or function has.
    public var usualType: String
    public var options: [Option]
    /// The words that can come after the arguments: a type ends before one.
    public var clauseStarts: Set<String>
    /// The words a body can start with where it is not a string.
    public var bodyStarts: Set<String>
    /// Whether `DECLARE` starts a list of variables that ends at `BEGIN`,
    /// and is not a statement of its own for each.
    public var declaresInSections: Bool

    public init(
        functionModes: [String], procedureModes: [String], argumentNamesAreOptional: Bool, hasDefaults: Bool,
        returnsSets: Bool, languages: [String], returnTypes: [String], usualType: String, options: [Option],
        clauseStarts: Set<String>, bodyStarts: Set<String>, declaresInSections: Bool
    ) {
        self.functionModes = functionModes
        self.procedureModes = procedureModes
        self.argumentNamesAreOptional = argumentNamesAreOptional
        self.hasDefaults = hasDefaults
        self.returnsSets = returnsSets
        self.languages = languages
        self.returnTypes = returnTypes
        self.usualType = usualType
        self.options = options
        self.clauseStarts = clauseStarts
        self.bodyStarts = bodyStarts
        self.declaresInSections = declaresInSections
    }

    public func modes(of kind: CatalogObject.Kind) -> [String] { kind == .function ? functionModes : procedureModes }
}
