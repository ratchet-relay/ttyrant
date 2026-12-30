import CFreeTDS
import Foundation

/// Values as text. db-lib's own text for a date is `Jan  2 2026  3:04:05AM`
/// without its offset, and for 0.1 it is 0.10000000000000001.
enum SQLServerValue {
    /// `sql_variant`: db-lib hands over its bytes and not what type they are of.
    static let variant: Int32 = 98
    private static let guid: Int32 = 36

    static func text(_ type: Int32, _ data: UnsafePointer<BYTE>, _ length: Int32, _ connection: OpaquePointer) -> String {
        let bytes = UnsafeRawBufferPointer(start: data, count: max(0, Int(length)))
        // A damaged answer can have fewer bytes than its type takes.
        guard bytes.count >= size(of: type) else { return hex(bytes) }
        switch type {
        case Int32(SYBCHAR), Int32(SYBVARCHAR), Int32(SYBTEXT), Int32(SYBNVARCHAR), Int32(SYBNTEXT):
            return String(decoding: bytes, as: UTF8.self)
        case Int32(SYBINT1): return String(bytes[0])
        case Int32(SYBBIT): return bytes[0] == 0 ? "0" : "1"
        case Int32(SYBINT2): return String(bytes.loadUnaligned(as: Int16.self))
        case Int32(SYBINT4): return String(bytes.loadUnaligned(as: Int32.self))
        case Int32(SYBINT8): return String(bytes.loadUnaligned(as: Int64.self))
        case Int32(SYBFLT8): return number(bytes.loadUnaligned(as: Double.self).description)
        case Int32(SYBREAL): return number(bytes.loadUnaligned(as: Float.self).description)
        case Int32(SYBMSDATE), Int32(SYBMSTIME), Int32(SYBMSDATETIME2), Int32(SYBMSDATETIMEOFFSET):
            return moment(type, bytes.loadUnaligned(as: DBDATETIMEALL.self))
        case Int32(SYBDATETIME):
            let value = bytes.loadUnaligned(as: DBDATETIME.self)
            // Three-hundredths of a second, shown in thousandths as the server does.
            let thousandths = (Int(value.dttime) * 10 + 1) / 3
            return date(Int(value.dtdays)) + " " + time(thousandths * 10_000, digits: 3)
        case Int32(SYBDATETIME4):
            let value = bytes.loadUnaligned(as: DBDATETIME4.self)
            return date(Int(value.days)) + " " + time(Int(value.minutes) * 60 * 10_000_000, digits: 0)
        case Int32(SYBDECIMAL), Int32(SYBNUMERIC), Int32(SYBMONEY), Int32(SYBMONEY4), guid:
            var buffer = [BYTE](repeating: 0, count: 128)
            let count = dbconvert(connection, type, data, length, Int32(SYBCHAR), &buffer, 128)
            if count >= 0 { return String(decoding: buffer.prefix(Int(count)), as: UTF8.self).trimmingCharacters(in: .whitespaces) }
            return hex(bytes)
        default:
            return hex(bytes)
        }
    }

    /// The least a value of the type has.
    private static func size(of type: Int32) -> Int {
        switch type {
        case Int32(SYBINT1), Int32(SYBBIT): 1
        case Int32(SYBINT2): 2
        case Int32(SYBINT4), Int32(SYBREAL), Int32(SYBDATETIME4), Int32(SYBMONEY4): 4
        case Int32(SYBINT8), Int32(SYBFLT8), Int32(SYBDATETIME), Int32(SYBMONEY): 8
        case guid: 16
        case Int32(SYBMSDATE), Int32(SYBMSTIME), Int32(SYBMSDATETIME2), Int32(SYBMSDATETIMEOFFSET): MemoryLayout<DBDATETIMEALL>.size
        case Int32(SYBDECIMAL), Int32(SYBNUMERIC): MemoryLayout<DBNUMERIC>.size
        default: 0
        }
    }

    /// As few digits as say which number it is; without the `.0` of a whole one.
    private static func number(_ text: String) -> String {
        text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    private static let digits = Array("0123456789ABCDEF".utf8)

    static func hex(_ bytes: UnsafeRawBufferPointer) -> String {
        var text: [UInt8] = [0x30, 0x78]
        text.reserveCapacity(2 + bytes.count * 2)
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 15)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    static let ticksInDay = 24 * 3600 * 10_000_000

    /// The server sends a time with an offset in UTC, and the offset beside it.
    static func moment(_ type: Int32, _ value: DBDATETIMEALL) -> String {
        var day = Int(value.date)
        var ticks = Int(value.time)
        let digits = Int(value.time_prec)
        switch type {
        case Int32(SYBMSDATE): return date(day)
        case Int32(SYBMSTIME): return time(ticks, digits: digits)
        case Int32(SYBMSDATETIMEOFFSET):
            let offset = Int(value.offset)
            ticks += offset * 60 * 10_000_000
            if ticks < 0 { (ticks, day) = (ticks + ticksInDay, day - 1) }
            if ticks >= ticksInDay { (ticks, day) = (ticks - ticksInDay, day + 1) }
            let sign = offset < 0 ? "-" : "+"
            return date(day) + " " + time(ticks, digits: digits) + " " + sign + padded(abs(offset) / 60, 2) + ":" + padded(abs(offset) % 60, 2)
        default: return date(day) + " " + time(ticks, digits: digits)
        }
    }

    /// The day so many after 1900-01-01, in the calendar the server uses for
    /// all of its years, the Gregorian one.
    static func date(_ day: Int) -> String {
        // Counted from 0000-03-01, in eras of 400 years.
        let days = day + 693_901
        let era = (days >= 0 ? days : days - 146_096) / 146_097
        let dayOfEra = days - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let month = (5 * dayOfYear + 2) / 153
        let dayOfMonth = dayOfYear - (153 * month + 2) / 5 + 1
        let civilMonth = month < 10 ? month + 3 : month - 9
        let year = yearOfEra + era * 400 + (civilMonth <= 2 ? 1 : 0)
        return padded(year, 4) + "-" + padded(civilMonth, 2) + "-" + padded(dayOfMonth, 2)
    }

    /// A time of day from its ten-millionths of a second.
    static func time(_ ticks: Int, digits: Int) -> String {
        let seconds = ticks / 10_000_000
        let text = padded(seconds / 3600, 2) + ":" + padded(seconds / 60 % 60, 2) + ":" + padded(seconds % 60, 2)
        guard digits > 0 else { return text }
        return text + "." + padded(ticks % 10_000_000, 7).prefix(digits)
    }

    private static func padded(_ number: Int, _ width: Int) -> String {
        let text = String(number)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
}
