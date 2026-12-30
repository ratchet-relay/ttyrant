/// A row that others of its table refer to can go only after them.
extension EditableRows {
    /// A foreign key from the table to itself, as places in `columns`.
    package struct OwnReference: Equatable, Sendable {
        package var columns: [Int]
        package var referenced: [Int]
        /// As `TableDescription.ForeignKey` has it.
        package var onDelete = "NO ACTION"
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
            return OwnReference(columns: own, referenced: referenced, onDelete: key.onDelete)
        }
    }

    /// The places of `rows` in an order they can be deleted in: a row that
    /// keeps another from being deleted, or would be changed with it, goes
    /// before it, and before each row whose delete takes that one along. The
    /// rest stay as they are, a row and the one it cascades from too: what
    /// keeps the row there may be gone only with the other.
    func childrenFirst(_ rows: [[String?]]) -> [Int] {
        guard !ownReferences.isEmpty else { return Array(rows.indices) }
        var held: [(child: Int, parent: Int, blocks: Bool)] = []
        var takenBy = [[Int]](repeating: [], count: rows.count)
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
                    if reference.onDelete == "CASCADE" {
                        takenBy[child].append(parent)
                    } else {
                        held.append((child, parent, !reference.onDelete.hasPrefix("SET ")))
                    }
                }
            }
        }

        /// The row, and all whose delete takes it along.
        func takers(of row: Int) -> Set<Int> {
            var found: Set = [row]
            var reached = [row]
            while let place = reached.popLast() {
                for parent in takenBy[place] where found.insert(parent).inserted { reached.append(parent) }
            }
            return found
        }
        var blocking = [Set<Int>](repeating: [], count: rows.count)
        var all = blocking
        for (child, parent, blocks) in held {
            // A delete that takes the child along is not held up by it.
            let own = takers(of: child)
            for taker in takers(of: parent) where taker == parent || !own.contains(taker) {
                all[taker].insert(child)
                if blocks, !own.contains(taker) { blocking[taker].insert(child) }
            }
        }
        // In a circle, a row that would only be changed need not go first;
        // where the others alone make one, no order is right.
        let circles = Self.circles(all)
        let firm = all.indices.map { place in all[place].filter { circles[$0] != circles[place] || blocking[place].contains($0) } }
        let rest = Self.circles(firm)
        return Self.lastToFirst(firm.indices.map { place in firm[place].filter { rest[$0] != rest[place] }.sorted() })
    }

    /// For every place, one that stands for the circle it is in, by
    /// Kosaraju's algorithm: walked the other way, from the last one done,
    /// only the places of one circle are reached.
    private static func circles(_ next: [Set<Int>]) -> [Int] {
        var previous = [[Int]](repeating: [], count: next.count)
        for (place, following) in next.enumerated() {
            for other in following { previous[other].append(place) }
        }
        var circles = [Int?](repeating: nil, count: next.count)
        for start in lastToFirst(next.map(Array.init)).reversed() where circles[start] == nil {
            circles[start] = start
            var reached = [start]
            while let place = reached.popLast() {
                for other in previous[place] where circles[other] == nil {
                    circles[other] = start
                    reached.append(other)
                }
            }
        }
        return circles.enumerated().map { $1 ?? $0 }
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
