import Testing

@testable import TerminalEngine

@Suite struct BoldFilterTests {
    private func filtered(_ chunks: String...) -> String {
        var filter = BoldFilter()
        var output: [UInt8] = []
        for chunk in chunks { output += filter.filter(Array(chunk.utf8)[...]) }
        return String(decoding: output, as: UTF8.self)
    }

    private let e = "\u{1b}"

    @Test func plainTextAndOtherSequencesPassThrough() {
        #expect(filtered("ls -la\r\n") == "ls -la\r\n")
        #expect(filtered("\(e)[2J\(e)[1;1H\(e)]0;title\u{07}\(e)[?1h\(e)[1 q") == "\(e)[2J\(e)[1;1H\(e)]0;title\u{07}\(e)[?1h\(e)[1 q")
        #expect(filtered("\(e)[36m\(e)[0m\(e)[m") == "\(e)[36m\(e)[0m\(e)[m")
    }

    @Test func boldIsDroppedAndTheRestOfTheSequenceKept() {
        #expect(filtered("\(e)[1;36mDesktop\(e)[0m") == "\(e)[36mDesktop\(e)[0m")
        #expect(filtered("\(e)[0;1;4;31m") == "\(e)[0;4;31m")
        #expect(filtered("\(e)[;1m") == "\(e)[m")
    }

    @Test func aSequenceThatOnlySetsBoldDisappears() {
        #expect(filtered("a\(e)[1mb\(e)[1;1mc") == "abc")
    }

    @Test func numbersInsideExtendedColorsAreNotBold() {
        #expect(filtered("\(e)[38;5;1m") == "\(e)[38;5;1m")
        #expect(filtered("\(e)[1;38;2;1;1;1;48;5;1;1m") == "\(e)[38;2;1;1;1;48;5;1m")
        #expect(filtered("\(e)[38:5:1;1m") == "\(e)[38:5:1m")
    }

    @Test func aSequenceSplitOverChunksIsStillFiltered() {
        #expect(filtered("x\(e)", "[1", ";3", "6mDesktop") == "x\(e)[36mDesktop")
        #expect(filtered("\(e)", "\(e)[1m", "\(e)Mok") == "\(e)\(e)Mok")
    }

    @Test func anInterruptedSequenceIsPassedOnAsItIs() {
        #expect(filtered("\(e)[1\u{07}m") == "\(e)[1\u{07}m")
        #expect(filtered("\(e)[1\(e)[1;32m") == "\(e)[1\(e)[32m")
    }
}
