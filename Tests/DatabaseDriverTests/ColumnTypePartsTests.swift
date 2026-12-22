import DatabaseDriver
import Testing

@Suite struct ColumnTypePartsTests {
    private let driver = DriverCapabilities(
        typeAliases: ["int8": "bigint", "varchar": "character varying", "timestamptz": "timestamp with time zone"],
        typesWithLength: [["character", "bpchar"], ["numeric", "decimal"], ["timestamp"]], typesWithDecimals: ["numeric", "decimal"])

    @Test(arguments: [
        ("bigint", "bigint", nil, nil, "bigint"),
        ("INT8[]", "bigint[]", nil, nil, "bigint[]"),
        ("character varying(255)", "character varying", 255, nil, "character varying(255)"),
        ("character varying(7)[]", "character varying[]", 7, nil, "character varying(7)[]"),
        ("timestamp(6) with time zone", "timestamp with time zone", 6, nil, "timestamp(6) with time zone"),
        ("timestamptz(2)[]", "timestamp with time zone[]", 2, nil, "timestamp(2) with time zone[]"),
        (" numeric(10, 2) ", "numeric", 10, 2, "numeric(10,2)"),
        ("decimal(8,3) unsigned zerofill", "decimal unsigned zerofill", 8, 3, "decimal(8,3) unsigned zerofill"),
        ("interval day to second(3)", "interval day to second", 3, nil, "interval day to second(3)"),
        ("enum('a(1)','b')", "enum('a(1)','b')", nil, nil, "enum('a(1)','b')"),
        ("geometry(Point,4326)", "geometry(Point,4326)", nil, nil, "geometry(Point,4326)"),
        ("\"Odd(3)\"", "\"Odd(3)\"", nil, nil, "\"Odd(3)\""),
        ("", "", nil, nil, ""),
    ] as [(String, String, Int?, Int?, String)])
    func aTypeComesApart(type: String, name: String, length: Int?, decimals: Int?, written: String) {
        let parts = driver.parts(of: type)
        #expect(parts == ColumnTypeParts(name: name, length: length, decimals: decimals))
        #expect(parts.type == written)
    }

    @Test func onlySomeTypesTakeNumbers() {
        #expect(!driver.takesLength(driver.parts(of: "bigint")) && driver.takesLength(driver.parts(of: "varchar[]")))
        #expect(!driver.takesDecimals(driver.parts(of: "numeric")) && driver.takesDecimals(driver.parts(of: "numeric(5)")))
        #expect(!driver.takesDecimals(driver.parts(of: "varchar(5)")))
        // One not heard of has what the database says it has.
        #expect(driver.takesLength(driver.parts(of: "vector(3)")))
    }

    @Test func namesAreCompletedTheMostUsedFirst() {
        let driver = DriverCapabilities(
            columnTypes: ["character varying(255)", "bigint", "timestamp with time zone"], otherColumnTypes: ["int4range", "bit varying"],
            neededLengths: ["character varying": 255],
            typeAliases: ["int8": "bigint", "varbit": "bit varying", "varchar": "character varying", "timestamp": "timestamp without time zone"])
        #expect(driver.typeNames(startingWith: "INT") == ["int4range", "int8"])
        #expect(driver.typeNames(startingWith: "var") == ["varchar", "varbit"])
        #expect(driver.typeNames(startingWith: "").isEmpty && driver.typeNames(startingWith: "x").isEmpty)
        // Typed in full, a name is not made a longer one.
        #expect(driver.typeNames(startingWith: "times").first == "timestamp with time zone")
        #expect(driver.typeNames(startingWith: "timestamp").first == "timestamp")
        // One that cannot go without a length gets one.
        #expect(driver.parts(driver.parts(of: "int8"), renamed: "varchar").type == "character varying(255)")
        #expect(driver.parts(driver.parts(of: "varchar(9)"), renamed: "varchar").type == "character varying(9)")
    }

    @Test func numbersStayWhereTheyMeanTheSame() {
        let price = driver.parts(of: "numeric(10,2)")
        #expect(driver.parts(price, renamed: "decimal").type == "decimal(10,2)")
        #expect(driver.parts(price, renamed: "varchar").type == "character varying")
        #expect(driver.parts(price, renamed: "varchar(9)").type == "character varying(9)")
        #expect(driver.parts(driver.parts(of: "varchar(9)"), renamed: "bpchar").type == "bpchar(9)")
    }
}
