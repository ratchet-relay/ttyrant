/// How much a table holds, as far as its server knows.
public struct TableStatistics: Codable, Equatable, Sendable {
    /// About how many rows it has; nil when the server has not counted yet.
    public var rowCount: Int?
    /// What it takes on disk with its indexes, a partitioned one with all
    /// its partitions; nil when this user may not know.
    public var bytes: Int?

    public init(rowCount: Int? = nil, bytes: Int? = nil) {
        self.rowCount = rowCount
        self.bytes = bytes
    }
}

/// How a server would run a statement, by its own estimate. It holds all the
/// server says, values from rows among it: what may not have those gets a
/// `ReviewPlan`.
public struct QueryPlan: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable {
        /// What a step does, in words every database shares.
        public enum Role: String, Codable, Equatable, Sendable {
            /// Reads all of a table, or all of an index.
            case scan
            /// Finds rows through an index.
            case indexLookup
            case join
            case sort
            case aggregate
            case other

            /// One this version does not know is `other`.
            public init(from decoder: any Decoder) throws {
                self = Role(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
            }
        }

        /// Something else the server says of a step, for a person to read.
        public struct Detail: Codable, Equatable, Sendable {
            /// In the server's words, such as `Filter`.
            public var label: String
            public var value: String

            public init(_ label: String, _ value: String) {
                self.label = label
                self.value = value
            }
        }

        /// What a step that reads a table to its end tests a column for, where all
        /// it tests is columns compared with fixed values.
        public struct Condition: Codable, Equatable, Sendable {
            /// What the column is compared as.
            public enum Comparison: String, Codable, Equatable, Sendable {
                case itself, text, number
            }

            /// What is around the column, which keeps an index on it from being used.
            public enum Wrapper: String, Codable, Equatable, Sendable {
                case lower, upper, trim
                /// The day of a time.
                case day
                /// A value in place of null, which is not the one compared with.
                case fallback
                /// Another type, which has the same value.
                case cast
            }

            public var column: String
            public var comparison: Comparison
            /// About how many of the table's rows pass each time it runs, for all processes.
            /// Where the step tests other columns too, those that pass all of it: a plan says no more.
            public var rowsKept: Double
            /// Whether it is for more than one value: `<`, `>=` and so on.
            public var isRange: Bool
            /// Nil for the column itself.
            public var wrapper: Wrapper?
            /// Where the column is compared as another type: the types, by the
            /// server's names, that write this value the same way themselves.
            public var typesOfValue: [String]
            /// The one value that it is compared with, as the server writes it
            /// in SQL, where the driver looks at that. It can be from a row, or a parameter.
            public var value: String?
            /// Whether it may be compared in a way that an index on the column does not serve, as under another collation.
            public var isInDoubt = false

            public init(
                column: String, comparison: Comparison = .itself, rowsKept: Double, isRange: Bool = false, wrapper: Wrapper? = nil,
                typesOfValue: [String] = [], value: String? = nil
            ) {
                self.column = column
                self.comparison = comparison
                self.rowsKept = rowsKept
                self.isRange = isRange
                self.wrapper = wrapper
                self.typesOfValue = typesOfValue
                self.value = value
            }

            /// Whether two values, as a plan writes them, are different under
            /// any collation. False where that is not clear.
            public static func areDifferent(_ one: String, _ other: String) -> Bool {
                func plain(_ text: String) -> (text: String, isText: Bool)? {
                    // PostgreSQL writes `'-1'::integer` beside a plain `5`.
                    if let number = text.wholeMatch(of: /'(-?[0-9.]+)'::(?:smallint|integer|bigint|numeric)/) { return (String(number.output.1), false) }
                    if let quoted = text.wholeMatch(of: /'([A-Za-z0-9 _.:-]*)'(?:::.*)?/) { return (quoted.output.1.lowercased().replacing(/^ +| +$/, with: ""), true) }
                    return text.wholeMatch(of: /-?[0-9.]+/).map { (String($0.output), false) }
                }
                // A day and a time at midnight can be equal, and are not written alike.
                func timeType(_ text: String) -> Substring? { text.firstMatch(of: /'::((?:date|time).*)$/)?.output.1 }
                guard timeType(one) == timeType(other), let one = plain(one), let other = plain(other), one.isText == other.isText else { return false }
                // `'5.0'` and `'5'` can be one number.
                // And `nan`, which no number is equal to, is one value.
                if let first = Double(one.text), let second = Double(other.text), !(first.isNaN && second.isNaN) { return first != second }
                return one.text != other.text
            }

            /// The column that a condition compares, read by what matches one
            /// comparison. Nil where any part of it is something else, or of another column.
            public static func column(
                in text: String, and: String,
                _ comparison: (Substring) -> (column: String, as: Comparison, isRange: Bool, end: String.Index)?
            ) -> (name: String, as: Comparison, isRange: Bool)? {
                guard let all = comparisons(in: text, and: and, comparison), let first = all.first,
                    all.allSatisfy({ $0.column == first.column && $0.as == first.as })
                else { return nil }
                return (first.column, first.as, all.contains(where: \.isRange))
            }

            /// All that a condition compares, each with its own text. Nil where any part of it is something else.
            public static func comparisons(
                in text: String, and: String,
                _ comparison: (Substring) -> (column: String, as: Comparison, isRange: Bool, end: String.Index)?
            ) -> [(column: String, as: Comparison, isRange: Bool, text: Substring)]? {
                if let only = comparison(text[...]), only.end == text.endIndex { return [(only.column, only.as, only.isRange, text[...])] }
                guard text.hasPrefix("("), text.hasSuffix(")") else { return nil }
                var rest = text.dropFirst().dropLast()
                var found: [(column: String, as: Comparison, isRange: Bool, text: Substring)] = []
                while let next = comparison(rest) {
                    found.append((next.column, next.as, next.isRange, rest[..<next.end]))
                    rest = rest[next.end...]
                    if rest.isEmpty { return found }
                    guard rest.hasPrefix(and) else { return nil }
                    rest = rest.dropFirst(and.count)
                }
                return nil
            }
        }

        /// What a count of rows is compared for, where that is only whether there are any.
        public enum CountTest: String, Codable, Equatable, Sendable {
            case isAny, isNone

            /// Of a comparison without its spaces, and with nothing in place
            /// of the count: `>0`, or `0<`. Nil where it asks for more than that.
            public init?(_ comparison: String) {
                switch comparison {
                case ">0", ">=1", "<>0", "0<", "1<=", "0<>": self = .isAny
                case "=0", "<1", "<=0", "0=", "1>", "0>=": self = .isNone
                default: return nil
                }
            }

            /// Whether the comparison whose parenthesis is at `start` is all of a condition, and so is made for
            /// every row. False where it is one of several that must all hold, as the server may test the others
            /// first. Nil for anything else, such as an `or`.
            public static func isAlone(from start: String.Index, in text: String, escapesWithBackslash: Bool) -> Bool? {
                let quoted = escapesWithBackslash ? /'(?:[^'\\]|\\.|'')*'/.dotMatchesNewlines() : /'(?:[^']|'')*'/.dotMatchesNewlines()
                var depth = 0, startDepth: Int?, words: [Set<String>] = [[], []]
                var index = text.startIndex
                while index < text.endIndex {
                    if index == start { startDepth = depth }
                    let rest = text[index...]
                    if let match = rest.prefixMatch(of: quoted) ?? rest.prefixMatch(of: /(?:`(?:[^`]|``)*`|"(?:[^"]|"")*"|\w+)/) {
                        if depth < 2 { words[depth].insert(match.output.lowercased()) }
                        index = match.range.upperBound
                        continue
                    }
                    switch text[index] {
                    case "(": depth += 1
                    case ")": depth -= 1
                    case " ": break
                    case let sign: if (0...1).contains(depth) { words[depth].insert(String(sign)) }
                    }
                    guard depth >= 0 else { return nil }
                    index = text.index(after: index)
                }
                guard let startDepth, startDepth < 2, words[0].isEmpty else { return nil }
                if startDepth == 0 || words[1].isEmpty { return true }
                let others: Set = ["or", "xor", "not", "between", "case", "is", "in", "like", "=", "<", ">"]
                return words[1].contains("and") && words[1].isDisjoint(with: others) ? false : nil
            }
        }

        /// A subquery's count of all its rows that is only asked whether there are any.
        public struct TestedCount: Codable, Equatable, Sendable {
            public var test: CountTest
            /// About how often it is made: less than `timesRun` where a limit stops the query around it early.
            public var runs: Double
            /// The same where the server tests the other conditions on a row first, and counts only for those that pass.
            public var leastRuns: Double
            /// Whether the statement makes the same count again for something else, such as to show it.
            public var isUsedElsewhere: Bool

            public init(_ test: CountTest, runs: Double, leastRuns: Double? = nil, isUsedElsewhere: Bool = false) {
                self.test = test
                self.runs = runs
                self.leastRuns = min(leastRuns ?? runs, runs)
                self.isUsedElsewhere = isUsedElsewhere
            }
        }

        /// How a step finds its rows by indexes.
        public indirect enum Lookup: Codable, Equatable, Sendable {
            /// By one, with the columns that each have to equal something.
            case index(String, columns: [String])
            /// The rows that any of these finds.
            case any([Lookup])
            /// The rows that all of these find.
            case all([Lookup])
        }

        /// What a step that sorts all rows of one table sorts them by, where that is one
        /// column in an order that an index on it gives, and a limit takes only the first of them.
        public struct FirstRows: Codable, Equatable, Sendable {
            public var column: String
            /// The part of the rows that is taken, with those that an offset passes over.
            public var share: Double

            public init(column: String, share: Double) {
                self.column = column
                self.share = share
            }
        }

        public var role: Role
        /// What the server calls it, such as `Bitmap Heap Scan`.
        public var name: String
        /// The table it reads or changes, by its own name where the server
        /// gives that, and else by the one the statement gives it.
        public var table: String?
        /// The schema of `table`, where the server says.
        public var schema: String?
        public var index: String?
        /// What it costs with the steps inside it, in the server's own unit:
        /// to be compared within one plan only.
        public var cost: Double?
        /// About how many rows it gives each time it runs.
        public var rowCount: Double?
        /// About how many times it runs, where `cost` is that of one run, as
        /// for the inner side of a loop; nil where the cost is for them all.
        public var timesRun: Double?
        /// What it costs by itself, without the steps inside it, for all the
        /// times it runs, to be shown as a part of the sum of them all. That
        /// can be less than what the plan costs, as a server may count again
        /// what it does once and keeps. Nil where the server does not say.
        public var ownCost: Double?
        /// About how many rows it gives in all the times it runs.
        public var totalRows: Double?
        /// Whether several processes run it at once, and its rows and runs are
        /// those of one of them.
        public var isPerProcess: Bool
        public var details: [Detail]
        /// Whether it gives only the rows that pass a condition, understood or not. How many those are is an estimate.
        public var isSelective: Bool
        /// Nil also where the driver does not say.
        public var lookup: Lookup?
        /// The columns it tests, of which a row has to pass each. Empty also where the driver does not understand all that is tested.
        public var conditions: [Condition]
        /// For the first step of such a subquery. Nil also where it is not known how often it runs.
        public var testedCount: TestedCount?
        /// Nil also where the plan does not show a limit. The table is that of the step inside it.
        public var firstRows: FirstRows?
        /// The steps it takes its rows from.
        public var steps: [Step]

        public init(
            _ role: Role, name: String, table: String? = nil, schema: String? = nil, index: String? = nil,
            cost: Double? = nil, rowCount: Double? = nil, timesRun: Double? = nil, ownCost: Double? = nil,
            totalRows: Double? = nil, isPerProcess: Bool = false, details: [Detail] = [], isSelective: Bool = false,
            lookup: Lookup? = nil, conditions: [Condition] = [], testedCount: TestedCount? = nil, firstRows: FirstRows? = nil, steps: [Step] = []
        ) {
            self.role = role
            self.name = name
            self.table = table
            self.schema = schema
            self.index = index
            self.cost = cost
            self.rowCount = rowCount
            self.timesRun = timesRun
            self.ownCost = ownCost
            self.totalRows = totalRows
            self.isPerProcess = isPerProcess
            self.details = details
            self.isSelective = isSelective
            self.lookup = lookup
            self.conditions = conditions
            self.testedCount = testedCount
            self.firstRows = firstRows
            self.steps = steps
        }
    }

    public var steps: [Step]
    /// Whether it was made for the sample values given, and other values
    /// could have another plan.
    public var dependsOnValues: Bool

    public init(steps: [Step], dependsOnValues: Bool = false) {
        self.steps = steps
        self.dependsOnValues = dependsOnValues
    }
}

/// A sample value for a parameter of a statement to be planned. A number is
/// told from a text, as a server may not use an index for the wrong one.
public enum SampleValue: Codable, Equatable, Sendable {
    case null
    /// As SQL writes it, so that no digit is lost.
    case number(String)
    case text(String)
}

/// What a driver can plan.
public struct PlanSupport: Codable, Equatable, Sendable {
    public enum Parameters: String, Codable, Equatable, Sendable {
        /// Planned for any value; sample values are not used.
        case anyValue
        /// Each needs a sample value.
        case sampleValues
    }

    public var parameters: Parameters
    /// Why statements that change rows are not planned, as a sentence for
    /// the user; nil where they are.
    public var changesRefusal: String?

    public init(parameters: Parameters, changesRefusal: String? = nil) {
        self.parameters = parameters
        self.changesRefusal = changesRefusal
    }
}

/// How long a connection that only looks may keep its server busy.
public struct ReadLimits: Codable, Equatable, Sendable {
    /// For one statement, in seconds.
    public var seconds: Int
    /// For one wait for a lock, in seconds.
    public var lockSeconds: Int

    public init(seconds: Int = 5, lockSeconds: Int = 1) {
        self.seconds = seconds
        self.lockSeconds = lockSeconds
    }
}
