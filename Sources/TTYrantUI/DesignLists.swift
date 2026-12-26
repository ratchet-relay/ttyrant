import AppKit
import DatabaseDriver

/// The columns of the designer's grid of foreign keys, in order.
enum ForeignKeyField: String, DesignListField {
    case name = "Name"
    case columns = "Columns"
    case table = "Referenced Table"
    case referencedColumns = "Referenced Columns"
    case onDelete = "On Delete"
    case onUpdate = "On Update"

    var isTyped: Bool { self == .name }
    var picksSeveral: Bool { self == .columns || self == .referencedColumns }
    var width: CGFloat {
        switch self {
        case .name: 210
        case .columns, .referencedColumns: 180
        case .table: 200
        case .onDelete, .onUpdate: 120
        }
    }
}

/// The foreign keys of the table being designed.
struct ForeignKeyList: DesignList {
    let model: TableDesignModel

    var rows: [DesignListRow] {
        model.design.foreignKeys.map { .init(id: $0.id, isDropped: $0.isDropped, isGone: model.design.isGone($0)) }
    }
    var isLocked: Bool { model.isHalfApplied }
    var picked: Set<Int> {
        get { model.pickedForeignKeys }
        nonmutating set { model.pickedForeignKeys = newValue }
    }
    var rowToEdit: Int? {
        get { model.foreignKeyToEdit }
        nonmutating set { model.foreignKeyToEdit = newValue }
    }

    func text(in field: ForeignKeyField, of id: Int) -> String {
        model.design.foreignKeys.first { $0.id == id }.map { model.text(in: field, of: $0) } ?? ""
    }
    func has(_ field: ForeignKeyField, _ id: Int) -> Bool { true }
    func type(_ text: String, in field: ForeignKeyField, of id: Int) {
        guard field == .name else { return }
        model.edit { $0[foreignKey: id]?.name = text }
    }
    func drop() { model.dropForeignKeys() }

    func menu(for field: ForeignKeyField, of id: Int) -> NSMenu {
        let menu = NSMenu(model.choices(in: field, of: id))
        if field == .table || field == .referencedColumns {
            // One that failed is tried again, for the next time the menu opens.
            let failure = model.tablesProblem
            model.loadTablesIfNeeded()
            if let failure {
                menu.say("The tables could not be read: \(failure)")
            } else if model.isReadingTables {
                menu.say("Reading the tables…")
            }
        }
        if menu.items.isEmpty { menu.say(field == .referencedColumns ? "Pick a table first" : "The table has no columns yet") }
        return menu
    }
}

/// The columns of the designer's grid of indexes, in order.
enum IndexField: String, DesignListField {
    case name = "Name"
    case columns = "Columns"
    case unique = "Unique"
    case method = "Method"

    var isTyped: Bool { self == .name }
    var picksSeveral: Bool { self == .columns }
    var width: CGFloat {
        switch self {
        case .name: 210
        case .columns: 400
        case .unique: 80
        case .method: 110
        }
    }
}

/// The indexes of the table being designed, without those of its keys.
struct IndexList: DesignList {
    let model: TableDesignModel

    var rows: [DesignListRow] {
        model.design.indexes.map { .init(id: $0.id, isDropped: $0.isDropped, isGone: model.design.isGone($0)) }
    }
    var isLocked: Bool { model.isHalfApplied }
    var picked: Set<Int> {
        get { model.pickedIndexes }
        nonmutating set { model.pickedIndexes = newValue }
    }
    var rowToEdit: Int? {
        get { model.indexToEdit }
        nonmutating set { model.indexToEdit = newValue }
    }

    private func index(_ id: Int) -> TableDesign.Index? { model.design.indexes.first { $0.id == id } }

    func text(in field: IndexField, of id: Int) -> String { index(id).map { model.text(in: field, of: $0) } ?? "" }
    func has(_ field: IndexField, _ id: Int) -> Bool {
        guard let index = index(id), !index.isForConstraint else { return false }
        return field != .unique || index.value.isUnique || TableDesignModel.isOrdered(index.value.method)
    }
    func type(_ text: String, in field: IndexField, of id: Int) {
        guard field == .name else { return }
        model.edit { $0[index: id]?.name = text }
    }
    func drop() { model.dropIndexes() }

    func menu(for field: IndexField, of id: Int) -> NSMenu {
        let menu = NSMenu(model.choices(in: field, of: id))
        if menu.items.isEmpty { menu.say("The table has no columns yet") }
        return menu
    }
}

/// The columns of the designer's grid of unique and check constraints.
enum ConstraintField: String, DesignListField {
    case name = "Name"
    case kind = "Type"
    case columns = "Columns"
    case expression = "Expression"

    var isTyped: Bool { self == .name || self == .expression }
    var picksSeveral: Bool { self == .columns }
    var width: CGFloat {
        switch self {
        case .name: 210
        case .kind: 100
        case .columns: 220
        case .expression: 400
        }
    }
}

/// The unique and check constraints of the table being designed.
struct ConstraintList: DesignList {
    let model: TableDesignModel

    var rows: [DesignListRow] {
        model.design.constraints.map { .init(id: $0.id, isDropped: $0.isDropped, isGone: model.design.isGone($0)) }
    }
    var isLocked: Bool { model.isHalfApplied }
    var picked: Set<Int> {
        get { model.pickedConstraints }
        nonmutating set { model.pickedConstraints = newValue }
    }
    var rowToEdit: Int? {
        get { model.constraintToEdit }
        nonmutating set { model.constraintToEdit = newValue }
    }

    private func constraint(_ id: Int) -> TableDesign.Constraint? { model.design.constraints.first { $0.id == id } }

    func text(in field: ConstraintField, of id: Int) -> String {
        constraint(id).map { model.text(in: field, of: $0) } ?? ""
    }
    func has(_ field: ConstraintField, _ id: Int) -> Bool {
        guard let constraint = constraint(id) else { return false }
        return switch field {
        case .name: true
        case .kind: constraint.isNew
        case .columns: constraint.value.kind == .unique
        case .expression: constraint.value.kind == .check
        }
    }
    func type(_ text: String, in field: ConstraintField, of id: Int) {
        switch field {
        case .name: model.edit { $0[constraint: id]?.name = text }
        case .expression: model.edit { $0[constraint: id]?.expression = text }
        case .kind, .columns: break
        }
    }
    func drop() { model.dropConstraints() }

    func menu(for field: ConstraintField, of id: Int) -> NSMenu {
        let menu = NSMenu(model.choices(in: field, of: id))
        if menu.items.isEmpty { menu.say("The table has no columns yet") }
        return menu
    }
}

/// The columns of the designer's grid of triggers. What a trigger does is
/// its statement, edited under the grid.
enum TriggerField: String, DesignListField {
    case name = "Name"
    case enabled = "Enabled"
    case comment = "Comment"

    var isTyped: Bool { self != .enabled }
    var width: CGFloat {
        switch self {
        case .name: 240
        case .enabled: 90
        case .comment: 400
        }
    }
}

/// The triggers of the table being designed.
struct TriggerList: DesignList {
    let model: TableDesignModel

    var fields: [TriggerField] {
        let capabilities = model.capabilities
        return TriggerField.allCases.filter { field in
            switch field {
            case .name: true
            case .enabled: capabilities.canDisableTriggers
            case .comment: capabilities.hasTriggerComments
            }
        }
    }
    var rows: [DesignListRow] {
        model.design.triggers.map { .init(id: $0.id, isDropped: $0.isDropped, isGone: $0.isDropped) }
    }
    var isLocked: Bool { model.isHalfApplied }
    var picked: Set<Int> {
        get { model.pickedTriggers }
        nonmutating set { model.pickedTriggers = newValue }
    }
    var rowToEdit: Int? {
        get { model.triggerToEdit }
        nonmutating set { model.triggerToEdit = newValue }
    }

    func text(in field: TriggerField, of id: Int) -> String {
        guard let value = model.design[trigger: id] else { return "" }
        return switch field {
        case .name: value.name
        case .enabled: value.isEnabled ? "Yes" : "No"
        case .comment: value.comment
        }
    }
    func has(_ field: TriggerField, _ id: Int) -> Bool { true }
    func type(_ text: String, in field: TriggerField, of id: Int) {
        switch field {
        case .name: model.rename(trigger: id, to: text)
        case .comment: model.edit { $0[trigger: id]?.comment = text }
        case .enabled: break
        }
    }
    func drop() { model.dropTriggers() }

    func menu(for field: TriggerField, of id: Int) -> NSMenu {
        guard field == .enabled, let value = model.design[trigger: id] else { return NSMenu() }
        return NSMenu(
            [true, false].map { isEnabled in
                DesignChoice(title: isEnabled ? "Yes" : "No", isPicked: isEnabled == value.isEnabled) {
                    model.edit { $0[trigger: id]?.isEnabled = isEnabled }
                }
            })
    }
}
