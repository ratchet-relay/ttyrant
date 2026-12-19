/// Takes "bold" out of what a program writes, for an emulator that can only
/// draw bold text in a heavier font. It drops the bold parameter (1) from
/// SGR sequences (`ESC [ ... m`) and passes every other byte through, also
/// when a sequence arrives split over several chunks.
public struct BoldFilter {
    private enum State {
        case ground
        case escape
        case csi
    }

    private var state = State.ground
    /// The sequence being read, from its ESC on.
    private var pending: [UInt8] = []

    private static let escape: UInt8 = 0x1b
    /// Longer than any real SGR sequence; past this the bytes go through as they are.
    private static let limit = 256

    public init() {}

    public mutating func filter(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        if state == .ground, !bytes.contains(Self.escape) { return bytes }

        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + pending.count)
        for byte in bytes {
            switch state {
            case .ground:
                if byte == Self.escape {
                    pending = [byte]
                    state = .escape
                } else {
                    output.append(byte)
                }
            case .escape:
                if byte == UInt8(ascii: "[") {
                    pending.append(byte)
                    state = .csi
                } else if byte == Self.escape {
                    output.append(contentsOf: pending)
                } else {
                    output.append(contentsOf: pending)
                    output.append(byte)
                    state = .ground
                }
            case .csi:
                switch byte {
                case 0x20...0x3f where pending.count < Self.limit:
                    pending.append(byte)
                case 0x40...0x7e:
                    pending.append(byte)
                    output.append(contentsOf: byte == UInt8(ascii: "m") ? Self.withoutBold(pending) : pending)
                    state = .ground
                case Self.escape:
                    output.append(contentsOf: pending)
                    pending = [byte]
                    state = .escape
                default:
                    output.append(contentsOf: pending)
                    output.append(byte)
                    state = .ground
                }
            }
        }
        return output[...]
    }

    /// A whole `ESC [ parameters m` sequence with its bold parameters removed,
    /// or nothing when bold was all it set.
    static func withoutBold(_ sequence: [UInt8]) -> [UInt8] {
        let body = sequence.dropFirst(2).dropLast()
        // A private marker or an intermediate byte makes it something other than SGR.
        guard body.allSatisfy({ (0x30...0x3b).contains($0) }) else { return sequence }

        let parameters = body.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        var kept: [ArraySlice<UInt8>] = []
        var index = parameters.startIndex
        while index < parameters.endIndex {
            let parameter = parameters[index]
            if parameter.elementsEqual([UInt8(ascii: "1")]) {
                index += 1
                continue
            }
            // An extended color takes the next parameters with it: `38;5;n`
            // or `38;2;r;g;b`. A 1 among those is a number, not bold.
            var length = 1
            if ["38", "48", "58"].contains(where: { parameter.elementsEqual($0.utf8) }), index + 1 < parameters.endIndex {
                let kind = parameters[index + 1]
                if kind.elementsEqual([UInt8(ascii: "5")]) { length = 3 }
                if kind.elementsEqual([UInt8(ascii: "2")]) { length = 5 }
            }
            let end = min(index + length, parameters.endIndex)
            kept.append(contentsOf: parameters[index..<end])
            index = end
        }
        guard kept.count != parameters.count else { return sequence }
        guard !kept.isEmpty else { return [] }
        return [escape, UInt8(ascii: "[")] + Array(kept.joined(separator: [UInt8(ascii: ";")])) + [UInt8(ascii: "m")]
    }
}
