import Foundation

/// JSON as MariaDB writes a plan in, which Foundation does not read right:
/// before version 11 an object has a `table` for each table of a join, all
/// under that one name, and a quote in a text is written `\'`.
enum PlanJSON: Equatable {
    case object(Object)
    case array([PlanJSON])
    case string(String)
    /// As it was written.
    case number(String)
    case bool(Bool)
    case null

    struct Object: Equatable {
        /// In the order written, a name as often as it was.
        var members: [Member] = []

        struct Member: Equatable {
            var key: String
            var value: PlanJSON
        }

        /// The first of that name.
        subscript(key: String) -> PlanJSON? { members.first { $0.key == key }?.value }
    }

    /// Nil when it cannot be read, as when a quote inside a text is not marked.
    init?(_ text: String) {
        var reader = Reader(bytes: Array(text.utf8))
        guard let value = reader.value(depth: 0), reader.isAtEnd else { return nil }
        self = value
    }

    var object: Object? { if case .object(let object) = self { object } else { nil } }
    var string: String? { if case .string(let text) = self { text } else { nil } }

    /// MySQL writes many of its numbers as texts.
    var double: Double? {
        switch self {
        case .number(let text), .string(let text): Double(text)
        default: nil
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        private mutating func skipSpace() {
            while let byte = next, [0x20, 0x09, 0x0A, 0x0D].contains(byte) { index += 1 }
        }

        var isAtEnd: Bool {
            mutating get {
                skipSpace()
                return next == nil
            }
        }

        private mutating func take(_ sign: Character) -> Bool {
            skipSpace()
            guard next == sign.asciiValue else { return false }
            index += 1
            return true
        }

        mutating func value(depth: Int) -> PlanJSON? {
            // Deeper than any plan: the server is not to be trusted with our stack.
            guard depth < 200 else { return nil }
            if take("{") {
                var object = Object()
                if take("}") { return .object(object) }
                repeat {
                    guard take("\""), let key = string(), take(":"), let value = value(depth: depth + 1) else { return nil }
                    object.members.append(.init(key: key, value: value))
                } while take(",")
                return take("}") ? .object(object) : nil
            }
            if take("[") {
                var list: [PlanJSON] = []
                if take("]") { return .array(list) }
                repeat {
                    guard let value = value(depth: depth + 1) else { return nil }
                    list.append(value)
                } while take(",")
                return take("]") ? .array(list) : nil
            }
            if take("\"") { return string().map(PlanJSON.string) }
            let start = index
            while let byte = next, byte > 0x20, ![0x2C, 0x5D, 0x7D].contains(byte) { index += 1 }
            let word = String(decoding: bytes[start..<index], as: UTF8.self)
            switch word {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            default: return Double(word) == nil ? nil : .number(word)
            }
        }

        /// The rest of a string, its first quote taken.
        private mutating func string() -> String? {
            var text: [UInt8] = []
            while let byte = next {
                index += 1
                if byte == 0x22 { return String(decoding: text, as: UTF8.self) }
                guard byte == 0x5C else {
                    text.append(byte)
                    continue
                }
                guard let marked = next else { return nil }
                index += 1
                switch marked {
                case UInt8(ascii: "n"): text.append(0x0A)
                case UInt8(ascii: "t"): text.append(0x09)
                case UInt8(ascii: "r"): text.append(0x0D)
                case UInt8(ascii: "b"): text.append(0x08)
                case UInt8(ascii: "f"): text.append(0x0C)
                case UInt8(ascii: "u"):
                    guard var unit = hexadecimal() else { return nil }
                    // The second half of a character beyond the first 65,536.
                    if (0xD800..<0xDC00).contains(unit), index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 {
                        let start = index
                        index += 2
                        if let low = hexadecimal(), (0xDC00..<0xE000).contains(low) {
                            unit = 0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00)
                        } else {
                            index = start
                        }
                    }
                    text += Array(String(UnicodeScalar(unit).map(Character.init) ?? "\u{FFFD}").utf8)
                default: text.append(marked)
                }
            }
            return nil
        }

        private mutating func hexadecimal() -> UInt32? {
            guard index + 4 <= bytes.count, let unit = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16)
            else { return nil }
            index += 4
            return unit
        }
    }
}
