import DatabaseDriver

/// A tab that something of a database is designed or edited in, and that goes on under the name that gets.
@MainActor
protocol RenamedPane: AnyObject {
    func isEditor(of object: CatalogObject, database: String?, on connection: String) -> Bool
    /// Whether it has changes the database does not.
    var hasEditsOfObject: Bool { get }
    /// It is read again under the new name. Edits made while the statement ran are kept in view.
    func objectWasRenamed(to name: String)
}

extension TableDesignPane: RenamedPane {
    func isEditor(of object: CatalogObject, database: String?, on connection: String) -> Bool {
        !object.kind.isRoutine && !object.kind.isView
            && model.place == TablePlace(connection: connection, database: database, schema: object.schema, table: object.name)
    }
    var hasEditsOfObject: Bool { model.isEdited }
    func objectWasRenamed(to name: String) { model.tableWasRenamed(to: name) }
}

extension RoutinePane: RenamedPane {
    func isEditor(of object: CatalogObject, database: String?, on connection: String) -> Bool {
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
    func isEditor(of object: CatalogObject, database: String?, on connection: String) -> Bool {
        guard object.kind.isView, let viewTab else { return false }
        return savedConnectionID == connection && viewTab.name == object.name && viewTab.schema == object.schema && viewTab.database == database
    }
    var hasEditsOfObject: Bool { isEdited }
    func objectWasRenamed(to name: String) { viewWasRenamed(to: name) }
}
