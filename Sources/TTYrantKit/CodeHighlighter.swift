import Foundation

/// One stretch of code worth coloring. Plain names, operators and
/// punctuation are not tokens: they keep the text color.
public struct CodeToken: Equatable, Sendable {
    /// Each is named as in a theme's file, under `code`.
    public enum Kind: String, CaseIterable, Equatable, Sendable {
        case keyword
        /// A type's name: a built-in one, or a capitalized name where the
        /// language capitalizes types.
        case typeName = "type"
        case string
        case number
        case comment
        /// A name in quotes that make it one, such as SQL's `"Order"`.
        case quotedName
        /// Where a value goes in, such as SQL's `$1` or a macro's `{$name}`.
        case parameter
        case variable
        /// A program or function that a script runs.
        case command = "function"
        /// What a command is told with a dash, such as `--silent`.
        case option
    }

    public let kind: Kind
    /// In UTF-16 units of the line, or of the text where that says so.
    public let range: NSRange

    public init(kind: Kind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

/// What a tokenizer needs to know of a language: no grammar, only how its
/// comments, strings and words look. Enough to color a diff, which is seen
/// a line at a time and often starts in the middle of something.
public struct CodeLanguage: Equatable, Sendable {
    public struct StringRule: Equatable, Sendable {
        public var open: String
        public var close: String
        /// Whether a backslash escapes the character after it.
        public var escapes = true
        /// Whether the string may run on past the end of a line.
        public var multiline = false
    }

    public var name: String
    public var lineComments: [String] = []
    public var blockComment: (open: String, close: String)?
    /// Longest opening first where one starts another, as `"""` and `"`.
    public var strings: [StringRule] = []
    public var keywords: Set<String> = []
    public var types: Set<String> = []
    /// Whether a name starting with a capital letter is a type's.
    public var capitalizedTypes = false
    /// Whether keywords are matched in any case, as SQL's are.
    public var caseInsensitive = false
    /// Whether `@name` is a keyword: an attribute, annotation or decorator.
    public var atNames = false
    /// Whether a line starting with `#` is a preprocessor directive.
    public var preprocessor = false

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }

    /// The language of a file, by its name; nil when it is not one known.
    public static func forPath(_ path: String) -> CodeLanguage? {
        let name = (path as NSString).lastPathComponent
        if let language = byFileName[name] { return language }
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return byExtension[ext]
    }

    private static let byFileName: [String: CodeLanguage] = [
        "Makefile": .make, "GNUmakefile": .make, "Dockerfile": .shell, "Gemfile": .ruby, "Rakefile": .ruby,
        "Podfile": .ruby, "Brewfile": .ruby, ".bashrc": .shell, ".zshrc": .shell, ".profile": .shell,
        ".bash_profile": .shell, ".zprofile": .shell,
    ]

    private static let byExtension: [String: CodeLanguage] = {
        var table: [String: CodeLanguage] = [:]
        let languages: [(CodeLanguage, [String])] = [
            (.swift, ["swift"]),
            (.c, ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "hxx", "m", "mm", "metal"]),
            (.javaScript, ["js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts"]),
            (.java, ["java", "kt", "kts", "scala", "groovy", "gradle"]),
            (.cSharp, ["cs"]),
            (.go, ["go"]),
            (.rust, ["rs"]),
            (.python, ["py", "pyi", "pyw"]),
            (.ruby, ["rb", "rake", "gemspec"]),
            (.shell, ["sh", "bash", "zsh", "fish", "ksh"]),
            (.sql, ["sql"]),
            (.json, ["json", "jsonc", "json5"]),
            (.yaml, ["yml", "yaml"]),
            (.toml, ["toml"]),
            (.css, ["css", "scss", "sass", "less"]),
            (.markup, ["html", "htm", "xml", "plist", "svg", "xib", "storyboard", "entitlements", "vue"]),
            (.make, ["mk", "make"]),
            (.php, ["php"]),
            (.lua, ["lua"]),
        ]
        for (language, extensions) in languages {
            for ext in extensions { table[ext] = language }
        }
        return table
    }()

    private static func words(_ text: String) -> Set<String> {
        Set(text.split(separator: " ").map(String.init))
    }

    private static let doubleQuoted = StringRule(open: "\"", close: "\"")
    private static let singleQuoted = StringRule(open: "'", close: "'")
    private static let tripleDouble = StringRule(open: "\"\"\"", close: "\"\"\"", multiline: true)

    public static let swift = CodeLanguage(
        name: "Swift", lineComments: ["//"], blockComment: ("/*", "*/"),
        strings: [tripleDouble, doubleQuoted],
        keywords: words(
            "associatedtype class deinit enum extension fileprivate func import init inout internal let open operator private precedencegroup protocol public rethrows static struct subscript typealias var break case catch continue default defer do else fallthrough for guard if in repeat return throw switch where while as false is nil self super throws true try await async actor some any convenience dynamic final lazy mutating nonmutating optional override required unowned weak get set willSet didSet consuming borrowing nonisolated isolated package macro sending"
        ),
        types: words("Self Any"), capitalizedTypes: true, atNames: true)

    public static let c = CodeLanguage(
        name: "C", lineComments: ["//"], blockComment: ("/*", "*/"), strings: [doubleQuoted, singleQuoted],
        keywords: words(
            "auto break case const continue default do else enum extern for goto if inline register restrict return sizeof static struct switch typedef union volatile while class namespace template typename public private protected virtual override final new delete this throw try catch using operator friend explicit constexpr noexcept nullptr true false static_cast dynamic_cast reinterpret_cast const_cast decltype mutable concept requires co_await co_return co_yield self super nil YES NO NULL id instancetype"
        ),
        types: words(
            "void char short int long float double signed unsigned bool size_t ssize_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t uintptr_t intptr_t ptrdiff_t wchar_t char16_t char32_t auto BOOL"
        ),
        atNames: true, preprocessor: true)

    public static let javaScript = CodeLanguage(
        name: "JavaScript", lineComments: ["//"], blockComment: ("/*", "*/"),
        strings: [doubleQuoted, singleQuoted, StringRule(open: "`", close: "`", multiline: true)],
        keywords: words(
            "async await break case catch class const continue debugger default delete do else export extends finally for from function if import in instanceof let new of return static super switch this throw try typeof var void while with yield true false null undefined as interface type enum implements declare readonly abstract public private protected namespace keyof satisfies infer is"
        ),
        types: words("string number boolean any unknown never object symbol bigint"), capitalizedTypes: true,
        atNames: true)

    public static let java = CodeLanguage(
        name: "Java", lineComments: ["//"], blockComment: ("/*", "*/"),
        strings: [tripleDouble, doubleQuoted, singleQuoted],
        keywords: words(
            "abstract assert break case catch class const continue default do else enum extends final finally for goto if implements import instanceof interface native new package private protected public return static strictfp super switch synchronized this throw throws transient try volatile while true false null var record sealed permits yield fun val object when is in out data companion override open internal lateinit suspend inline reified typealias by init constructor def trait"
        ),
        types: words("void boolean byte char short int long float double"), capitalizedTypes: true, atNames: true)

    public static let cSharp = CodeLanguage(
        name: "C#", lineComments: ["//"], blockComment: ("/*", "*/"),
        strings: [StringRule(open: "@\"", close: "\"", escapes: false, multiline: true), doubleQuoted, singleQuoted],
        keywords: words(
            "abstract as base break case catch checked class const continue default delegate do else enum event explicit extern false finally fixed for foreach goto if implicit in interface internal is lock namespace new null operator out override params private protected public readonly ref return sealed sizeof stackalloc static struct switch this throw true try typeof unchecked unsafe using virtual volatile while async await var get set init record yield where"
        ),
        types: words("bool byte sbyte char decimal double float int uint long ulong short ushort object string void dynamic"),
        capitalizedTypes: true, preprocessor: true)

    public static let go = CodeLanguage(
        name: "Go", lineComments: ["//"], blockComment: ("/*", "*/"),
        strings: [doubleQuoted, singleQuoted, StringRule(open: "`", close: "`", escapes: false, multiline: true)],
        keywords: words(
            "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var true false nil iota"
        ),
        types: words(
            "bool byte complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr any comparable"
        ))

    public static let rust = CodeLanguage(
        name: "Rust", lineComments: ["//"], blockComment: ("/*", "*/"),
        // `'` starts a lifetime as often as a character: left alone.
        strings: [StringRule(open: "\"", close: "\"", multiline: true)],
        keywords: words(
            "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self static struct super trait true type unsafe use where while macro_rules union"
        ),
        types: words("bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize Self"),
        capitalizedTypes: true)

    public static let python = CodeLanguage(
        name: "Python", lineComments: ["#"],
        strings: [
            tripleDouble, StringRule(open: "'''", close: "'''", multiline: true), doubleQuoted, singleQuoted,
        ],
        keywords: words(
            "and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield True False None match case self"
        ),
        types: words("int float str bool bytes list dict set tuple object"), capitalizedTypes: true, atNames: true)

    public static let ruby = CodeLanguage(
        name: "Ruby", lineComments: ["#"], strings: [doubleQuoted, singleQuoted],
        keywords: words(
            "alias and begin break case class def do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield require require_relative attr_reader attr_writer attr_accessor private protected public"
        ),
        capitalizedTypes: true)

    public static let shell = CodeLanguage(
        name: "Shell", lineComments: ["#"],
        strings: [
            StringRule(open: "\"", close: "\"", multiline: true),
            StringRule(open: "'", close: "'", escapes: false, multiline: true),
        ],
        keywords: words(
            "if then else elif fi case esac for while until do done in function select return break continue local export readonly declare typeset unset shift source alias set trap exit eval exec FROM RUN CMD ENTRYPOINT COPY ADD ENV ARG WORKDIR EXPOSE USER LABEL VOLUME AS"
        ))

    public static let sql = CodeLanguage(
        name: "SQL", lineComments: ["--"], blockComment: ("/*", "*/"),
        strings: [StringRule(open: "'", close: "'", escapes: false, multiline: true)],
        keywords: words(
            "select from where and or not insert into values update set delete create alter drop table index view as on join left right inner outer full cross group by order having limit offset union all distinct case when then else end is null in exists between like ilike primary key foreign references unique default constraint check begin commit rollback transaction returning with recursive grant revoke function returns language trigger schema if replace cascade asc desc true false"
        ),
        types: words(
            "int integer bigint smallint serial bigserial text varchar char boolean bool date time timestamp timestamptz interval numeric decimal real double precision json jsonb uuid bytea"
        ),
        caseInsensitive: true)

    public static let json = CodeLanguage(
        name: "JSON", lineComments: ["//"], blockComment: ("/*", "*/"), strings: [doubleQuoted],
        keywords: words("true false null"))

    public static let yaml = CodeLanguage(
        name: "YAML", lineComments: ["#"], strings: [doubleQuoted, StringRule(open: "'", close: "'", escapes: false)],
        keywords: words("true false null yes no on off"))

    public static let toml = CodeLanguage(
        name: "TOML", lineComments: ["#"],
        strings: [
            tripleDouble, StringRule(open: "'''", close: "'''", escapes: false, multiline: true), doubleQuoted,
            StringRule(open: "'", close: "'", escapes: false),
        ],
        keywords: words("true false"))

    public static let css = CodeLanguage(
        name: "CSS", lineComments: ["//"], blockComment: ("/*", "*/"), strings: [doubleQuoted, singleQuoted],
        keywords: words("important inherit initial unset none auto"), atNames: true)

    /// HTML, XML and the files made of it.
    public static let markup = CodeLanguage(
        name: "Markup", blockComment: ("<!--", "-->"),
        // Apostrophes are common in text: only double quotes start a string.
        strings: [doubleQuoted])

    public static let make = CodeLanguage(
        name: "Make", lineComments: ["#"],
        keywords: words("ifeq ifneq ifdef ifndef else endif include define endef export override"))

    public static let php = CodeLanguage(
        name: "PHP", lineComments: ["//", "#"], blockComment: ("/*", "*/"), strings: [doubleQuoted, singleQuoted],
        keywords: words(
            "abstract and array as break case catch class clone const continue declare default do echo else elseif empty extends final finally fn for foreach function global if implements include include_once instanceof interface isset list match namespace new or print private protected public readonly require require_once return static switch throw trait try unset use var while yield true false null"
        ),
        capitalizedTypes: true)

    public static let lua = CodeLanguage(
        name: "Lua", lineComments: ["--"], blockComment: ("--[[", "]]"), strings: [doubleQuoted, singleQuoted],
        keywords: words(
            "and break do else elseif end false for function goto if in local nil not or repeat return then true until while"
        ))
}

/// Splits code into tokens a line at a time. What is still open at a line's
/// end, a block comment or a string that may span lines, is carried in the
/// state to the next one.
public enum CodeTokenizer {
    public enum State: Equatable, Sendable {
        case code
        case blockComment
        /// Inside the language's string rule at this index.
        case string(Int)
    }

    public static func tokens(in line: String, language: CodeLanguage, state: inout State) -> [CodeToken] {
        var scanner = Scanner(units: Array(line.utf16), language: language)
        let tokens = scanner.run(from: state)
        state = scanner.state
        return tokens
    }

    private struct Scanner {
        let units: [UInt16]
        let language: CodeLanguage
        var index = 0
        var tokens: [CodeToken] = []
        var state = State.code

        private let lineComments: [[UInt16]]
        private let blockOpen: [UInt16]?
        private let blockClose: [UInt16]?
        private let strings: [(open: [UInt16], close: [UInt16])]

        init(units: [UInt16], language: CodeLanguage) {
            self.units = units
            self.language = language
            lineComments = language.lineComments.map { Array($0.utf16) }
            blockOpen = language.blockComment.map { Array($0.open.utf16) }
            blockClose = language.blockComment.map { Array($0.close.utf16) }
            strings = language.strings.map { (Array($0.open.utf16), Array($0.close.utf16)) }
        }

        mutating func run(from start: State) -> [CodeToken] {
            switch start {
            case .code: break
            case .blockComment: blockComment(from: 0)
            case .string(let rule):
                if language.strings.indices.contains(rule) { string(rule, from: 0) }
            }
            if language.preprocessor, state == .code, let first = firstNonSpace(), units[first] == hash {
                index = first + 1
                while isWordUnit(at(index)) { index += 1 }
                add(.keyword, from: first)
            }
            while index < units.count, state == .code {
                let start = index
                let unit = units[index]
                // A block comment's opening can start like a line comment's, as Lua's `--[[`.
                if let blockOpen, matches(blockOpen, at: index) {
                    index += blockOpen.count
                    blockComment(from: start)
                } else if lineComments.contains(where: { matches($0, at: index) }) {
                    index = units.count
                    add(.comment, from: start)
                } else if let rule = strings.firstIndex(where: { matches($0.open, at: index) }) {
                    index += strings[rule].open.count
                    string(rule, from: start)
                } else if isDigit(unit), !isWordUnit(at(index - 1)) {
                    number()
                    add(.number, from: start)
                } else if language.atNames, unit == at, isWordStart(at(index + 1)) {
                    index += 1
                    while isWordUnit(at(index)) { index += 1 }
                    add(.keyword, from: start)
                } else if isWordStart(unit) {
                    while isWordUnit(at(index)) { index += 1 }
                    word(from: start)
                } else {
                    index += 1
                }
            }
            return tokens
        }

        private mutating func word(from start: Int) {
            let text = String(decoding: units[start..<index], as: UTF16.self)
            let key = language.caseInsensitive ? text.lowercased() : text
            if language.keywords.contains(key) {
                add(.keyword, from: start)
            } else if language.types.contains(key) {
                add(.typeName, from: start)
            } else if language.capitalizedTypes, units[start] >= 65, units[start] <= 90,
                // ALL_CAPS is a constant's name more often than a type's.
                units[start..<index].contains(where: { $0 >= 97 && $0 <= 122 })
            {
                add(.typeName, from: start)
            }
        }

        /// From inside a block comment to its end, or the line's.
        private mutating func blockComment(from start: Int) {
            guard let blockClose else { return }
            while index < units.count, !matches(blockClose, at: index) { index += 1 }
            if index < units.count {
                index += blockClose.count
                state = .code
            } else {
                state = .blockComment
            }
            add(.comment, from: start)
        }

        /// From inside a string to its end, or the line's.
        private mutating func string(_ rule: Int, from start: Int) {
            let close = strings[rule].close
            let options = language.strings[rule]
            state = .code
            while index < units.count {
                if options.escapes, units[index] == backslash {
                    index += 2
                } else if matches(close, at: index) {
                    index += close.count
                    add(.string, from: start)
                    return
                } else {
                    index += 1
                }
            }
            index = units.count
            if options.multiline { state = .string(rule) }
            add(.string, from: start)
        }

        /// Digits with a point and an exponent, a hex, octal or binary
        /// literal, digits grouped by underscores, and a type suffix.
        private mutating func number() {
            // In hex, `e` is a digit and a sign after it is not the exponent's.
            let hex = units[index] == zero && (at(index + 1) == x || at(index + 1) == upperX)
            while isWordUnit(at(index)) || (at(index) == dot && isDigit(at(index + 1))) {
                let unit = units[index]
                index += 1
                if !hex, unit == lowerE || unit == upperE, at(index) == plus || at(index) == minus,
                    isDigit(at(index + 1))
                {
                    index += 1
                }
            }
        }

        private mutating func add(_ kind: CodeToken.Kind, from start: Int) {
            guard index > start else { return }
            tokens.append(CodeToken(kind: kind, range: NSRange(location: start, length: index - start)))
        }

        private func firstNonSpace() -> Int? {
            units.firstIndex { $0 != space && $0 != tab }
        }

        private func at(_ position: Int) -> UInt16? {
            position >= 0 && position < units.count ? units[position] : nil
        }

        private func matches(_ pattern: [UInt16], at position: Int) -> Bool {
            guard !pattern.isEmpty, position + pattern.count <= units.count else { return false }
            return units[position..<position + pattern.count].elementsEqual(pattern)
        }

        private func isDigit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return unit >= 48 && unit <= 57
        }

        /// Letters, `_`, and anything past ASCII, which names may hold.
        private func isWordStart(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == underscore || unit > 127
        }

        private func isWordUnit(_ unit: UInt16?) -> Bool {
            isWordStart(unit) || isDigit(unit)
        }

        private let space: UInt16 = 32
        private let tab: UInt16 = 9
        private let hash: UInt16 = 35
        private let at: UInt16 = 64
        private let backslash: UInt16 = 92
        private let dot: UInt16 = 46
        private let underscore: UInt16 = 95
        private let plus: UInt16 = 43
        private let minus: UInt16 = 45
        private let lowerE: UInt16 = 101
        private let upperE: UInt16 = 69
        private let zero: UInt16 = 48
        private let x: UInt16 = 120
        private let upperX: UInt16 = 88
    }
}

extension GitDiff {
    /// Each line's tokens, by the line's id, in the language given. The
    /// old file's lines and the new one's are read apart, each carrying what
    /// is open from line to line; a hunk starts both afresh, as what came
    /// before it is not in the diff.
    public func tokens(in language: CodeLanguage) -> [Int: [CodeToken]] {
        var result: [Int: [CodeToken]] = [:]
        var old = CodeTokenizer.State.code
        var new = CodeTokenizer.State.code
        for line in lines {
            switch line.kind {
            case .hunk:
                old = .code
                new = .code
            case .note:
                break
            case .context:
                // Both sides read the line; the new side's reading is shown.
                _ = CodeTokenizer.tokens(in: line.text, language: language, state: &old)
                result[line.id] = CodeTokenizer.tokens(in: line.text, language: language, state: &new)
            case .added:
                result[line.id] = CodeTokenizer.tokens(in: line.text, language: language, state: &new)
            case .deleted:
                result[line.id] = CodeTokenizer.tokens(in: line.text, language: language, state: &old)
            }
        }
        return result
    }
}
