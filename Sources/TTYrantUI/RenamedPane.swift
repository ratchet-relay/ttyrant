import DatabaseDriver

/// A tab that something of a database is designed or edited in, and that goes on under the name that gets.
@MainActor
protocol RenamedPane: AnyObject {
    func isEditor(of object: CatalogObject, database: String?, on connection: String, in store: ConnectionStore) -> Bool
    /// Whether it has changes the database does not.
    var hasEditsOfObject: Bool { get }
    /// It is read again under the new name. Edits made while the statement ran are kept in view.
    func objectWasRenamed(to name: String)
}

extension TableDesignPane: RenamedPane {
    func isEditor(of object: CatalogObject, database: String?, on connection: String, in store: ConnectionStore) -> Bool {
        !object.kind.isRoutine && !object.kind.isView
            && model.place == TablePlace(connection: connection, database: database, schema: object.schema, table: model.place.table)
            && model.place.table.map { store.isName($0, of: object, connection, database: database) } == true
    }
    var hasEditsOfObject: Bool { model.isEdited }
    func objectWasRenamed(to name: String) { model.tableWasRenamed(to: name) }
}

extension RoutinePane: RenamedPane {
    func isEditor(of object: CatalogObject, database: String?, on connection: String, in store: ConnectionStore) -> Bool {
        var place = model.place
        // Without overloads the name is enough, and the arguments may have been changed since either was read.
        if model.driver?.capabilities.hasOverloads != true { place.routine.signature = object.signature }
        return place == RoutinePlace(connection: connection, database: database, routine: object)
    }
    var hasEditsOfObject: Bool { model.isEdited }
    func objectWasRenamed(to name: String) { model.routineWasRenamed(to: name) }
}

extension QueryPane: RenamedPane {
    /// Only a view's tab: a query keeps its text.
    func isEditor(of object: CatalogObject, database: String?, on connection: String, in store: ConnectionStore) -> Bool {
        guard object.kind.isView, let viewTab else { return false }
        return savedConnectionID == connection && viewTab.schema == object.schema && viewTab.database == database
            && viewTab.name.map { store.isName($0, of: object, connection, database: database) } == true
    }
    var hasEditsOfObject: Bool { isEdited }
    func objectWasRenamed(to name: String) { viewWasRenamed(to: name) }
}

extension ConnectionStore {
    /// Whether the name a tab has is that of `object`, which is as the tree has it. MySQL can keep another case than a name was made
    /// with, and the two are one unless the tree has both.
    fileprivate func isName(_ name: String, of object: CatalogObject, _ id: String, database: String?) -> Bool {
        guard name != object.name else { return true }
        guard name.caseInsensitiveCompare(object.name) == .orderedSame, case .loaded(let nodes)? = catalog(id, database: database) else { return false }
        let beside = object.schema.map { schema in nodes.first { $0.name == schema }?.children ?? [] } ?? nodes
        return !beside.contains { $0.name == name }
    }
}
