/// A row that others of its table refer to can go only after them.
extension EditableRows {
    /// A foreign key from the table to itself, as places in `columns`.
    package struct OwnReference: Equatable, Sendable {
        package var columns: [Int]
        package var referenced: [Int]
    }

    /// The table's foreign keys to itself that the result shows whole.
    /// `foldsNames`: the server takes `Users` and `users` for one table.
    static func ownReferences(
        of table: CatalogObject, _ keys: [TableDescription.ForeignKey], in columns: [Column?], foldsNames: Bool
    ) -> [OwnReference] {
        func isSame(_ one: String, _ other: String) -> Bool {
            foldsNames ? one.lowercased() == other.lowercased() : one == other
        }
        func places(_ names: [String]) -> [Int]? {
            let places = names.compactMap { name in columns.firstIndex { $0?.name == name } }
            return places.count == names.count && !places.isEmpty ? places : nil
        }
        return keys.compactMap { key in
            guard isSame(key.referencedTable, table.name),
                isSame(key.referencedSchema ?? table.schema ?? "", table.schema ?? key.referencedSchema ?? ""),
                key.columns.count == key.referencedColumns.count,
                let own = places(key.columns), let referenced = places(key.referencedColumns)
            else { return nil }
            return OwnReference(columns: own, referenced: referenced)
        }
    }

    /// The places of `rows` in an order they can be deleted in: each after
    /// those that refer to it, and otherwise as they are. Rows that refer to
    /// each other in a circle have no such order, and are not moved for it.
    func childrenFirst(_ rows: [[String?]]) -> [Int] {
        guard !ownReferences.isEmpty else { return Array(rows.indices) }
        var children = [[Int]](repeating: [], count: rows.count)
        var parents = children
        for reference in ownReferences {
            // With a NULL among them, the values refer to nothing.
            func values(_ row: [String?], _ places: [Int]) -> [[UInt8]]? {
                let values = places.compactMap { row[$0].map { Array($0.utf8) } }
                return values.count == places.count ? values : nil
            }
            var referenced: [[[UInt8]]: [Int]] = [:]
            for (place, row) in rows.enumerated() {
                if let values = values(row, reference.referenced) { referenced[values, default: []].append(place) }
            }
            for (child, row) in rows.enumerated() {
                guard let values = values(row, reference.columns) else { continue }
                for parent in referenced[values] ?? [] where parent != child {
                    children[parent].append(child)
                    parents[child].append(parent)
                }
            }
        }
        for place in children.indices { children[place].sort() }

        // The rows of one circle, by Kosaraju's algorithm: walked the other
        // way, from the last one done, only they are reached.
        var circles = [Int?](repeating: nil, count: rows.count)
        for start in Self.lastToFirst(children).reversed() where circles[start] == nil {
            circles[start] = start
            var reached = [start]
            while let place = reached.popLast() {
                for parent in parents[place] where circles[parent] == nil {
                    circles[parent] = start
                    reached.append(parent)
                }
            }
        }
        return Self.lastToFirst(children.indices.map { place in children[place].filter { circles[$0] != circles[place] } })
    }

    /// Every place, each after the ones that follow from it. Not recursive: a
    /// chain can be as long as the result.
    private static func lastToFirst(_ next: [[Int]]) -> [Int] {
        var order: [Int] = []
        var seen = [Bool](repeating: false, count: next.count)
        for start in next.indices where !seen[start] {
            seen[start] = true
            var path = [(place: start, done: 0)]
            while let (place, done) = path.last {
                guard done < next[place].count else {
                    order.append(place)
                    path.removeLast()
                    continue
                }
                path[path.count - 1].done += 1
                let following = next[place][done]
                if !seen[following] {
                    seen[following] = true
                    path.append((following, 0))
                }
            }
        }
        return order
    }
}
