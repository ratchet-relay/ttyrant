import DatabaseDriver
import Testing

@Suite struct TableListTests {
    private func list(_ kind: TableList.Column.Kind, _ values: [String: String?]) -> TableList {
        TableList(
            columns: [.init("Value", kind)],
            rows: values.map { .init(table: CatalogObject(kind: .table, name: $0.key), values: [$0.value]) })
    }

    private func names(_ list: TableList, by column: Int? = 0, ascending: Bool = true) -> [String] {
        list.sorted(by: column, ascending: ascending).map(\.table.name)
    }

    @Test func sizesSortByTheirBytes() {
        let sizes = list(.bytes, ["a": "900", "b": "10000", "c": "8192", "d": "0"])
        #expect(names(sizes) == ["d", "a", "c", "b"])
        #expect(names(sizes, ascending: false) == ["b", "c", "a", "d"])
    }

    /// A `Double` holds these two as one number.
    @Test func numbersPastADoubleAreToldApart() {
        let counters = list(.number, ["a": "18446744073709551615", "b": "18446744073709551614"])
        #expect(names(counters) == ["b", "a"])
    }

    @Test func whatHasNoValueIsLastEitherWay() {
        let rows = list(.estimate, ["a": nil, "b": "2", "c": nil, "d": "1"])
        #expect(names(rows) == ["d", "b", "a", "c"])
        #expect(names(rows, ascending: false) == ["b", "d", "a", "c"])
    }

    @Test func theSameValueGoesByName() {
        let owners = list(.text, ["t10": "ann", "t9": "ann", "t1": "Bob"])
        #expect(names(owners) == ["t9", "t10", "t1"])
        #expect(names(owners, ascending: false) == ["t1", "t9", "t10"])
        #expect(names(owners, by: nil) == ["t1", "t9", "t10"])
        #expect(names(owners, by: nil, ascending: false) == ["t10", "t9", "t1"])
        #expect(names(owners, by: 7) == ["t1", "t9", "t10"])
    }
}
