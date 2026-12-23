import DatabaseDriver

/// What Export Table in the Connections panel writes.
enum TableExport: String, CaseIterable {
    case structure = "Structure Only"
    case structureAndData = "Structure and Data"
    case data = "Data Only"

    /// A foreign table's rows are on another server, and INSERT statements
    /// would add them there again.
    static func choices(for kind: CatalogObject.Kind) -> [TableExport] {
        kind == .foreignTable ? [.structure, .data] : allCases
    }

    /// The export wizard for a table's or a view's rows, with the table's
    /// DDL or without.
    @MainActor
    func wizard(
        _ object: CatalogObject, database: String?, connection: String, driver: any DatabaseDriver,
        connect: @escaping () async throws -> any DatabaseConnection
    ) -> ExportWizardModel {
        let name = QueryText.qualified(object.name, schema: object.schema, in: driver.dialect)
        let isTable = object.kind == .table || object.kind == .foreignTable
        let sql = "select * from \(name)"
        return ExportWizardModel(
            query: ExportQuery(sql: sql, withoutLimit: sql, limitClause: nil, hasSeveralStatements: false),
            source: [connection, database].compactMap { $0 }.joined(separator: ", "),
            name: Self.fileName(object, database: database, driver: driver),
            title: "Export “\(object.name)”", driver: driver,
            table: isTable ? .init(object: object, includesStructure: self == .structureAndData) : nil,
            insertTable: name, connect: connect)
    }

    static func fileName(_ object: CatalogObject, database: String?, driver: any DatabaseDriver) -> String {
        let name = QueryText.qualified(object.name, schema: object.schema, in: driver.dialect)
        return QueryText.exportFileName(
            database: database, schema: object.schema, sql: "select * from \(name)", dialect: driver.dialect)
    }
}
