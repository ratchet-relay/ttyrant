import Foundation

/// The JSON of a plan. The members of an object are sorted by name, as
/// Foundation does not keep their order.
enum PlanJSON: Equatable {
    case object(Object)
    case array([PlanJSON])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    struct Object: Equatable {
        var members: [Member] = []

        struct Member: Equatable {
            var key: String
            var value: PlanJSON
        }

        subscript(key: String) -> PlanJSON? { members.first { $0.key == key }?.value }
    }

    /// Nil when it cannot be read.
    init?(_ text: String) {
        guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        self.init(value)
    }

    private init(_ value: Any) {
        self =
            switch value {
            case let object as [String: Any]:
                .object(.init(members: object.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: PlanJSON($0.value)) }))
            case let list as [Any]: .array(list.map { PlanJSON($0) })
            case let text as String: .string(text)
            case let number as NSNumber:
                CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.stringValue)
            default: .null
            }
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
}
