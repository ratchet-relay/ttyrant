import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

@Suite struct MonospacedFamiliesTests {
    @Test func everyFontThatSaysItIsMonospacedIsListed() {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName }).filter { !$0.hasPrefix(".") }
        #expect(families.contains("Menlo"))
        #expect(families.subtracting(Appearance.monospacedFamilies).isEmpty)
    }

    @Test func courierIsListedOnceAndOpens() {
        #expect(Appearance.monospacedFamilies.filter { $0 == "Courier" }.count == 1)
        var appearance = Appearance()
        appearance.terminalDefaults.font.family = "Courier"
        #expect(appearance.font.familyName == "Courier")
    }

    @Test func aFontWithOneWidthIsMonospacedWithoutTheFlag() throws {
        let font = try unflaggedMonospacedFont()
        #expect(!font.isFixedPitch)
        #expect(Appearance.isMonospaced(font))
    }

    @Test func proportionalAndMissingFontsAreNotListed() {
        #expect(!Appearance.monospacedFamilies.contains("Helvetica"))
        #expect(!Appearance.isMonospaced(family: "Helvetica"))
        #expect(!Appearance.isMonospaced(family: "No Such Font"))
    }
}

/// Andale Mono with what says that it is monospaced taken out, as most Nerd Fonts are.
func unflaggedMonospacedFont() throws -> NSFont {
    var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Andale Mono.ttf")))
    for table in 0..<(Int(bytes[4]) << 8 | Int(bytes[5])) {
        let entry = 12 + 16 * table
        let start = bytes[entry + 8..<entry + 12].reduce(0) { $0 << 8 | Int($1) }
        switch String(decoding: bytes[entry..<entry + 4], as: UTF8.self) {
        case "post": for index in 12..<16 { bytes[start + index] = 0 }  // isFixedPitch
        case "OS/2": bytes[start + 35] = 0  // PANOSE's proportion
        default: break
        }
    }
    let descriptor = try #require(CTFontManagerCreateFontDescriptorFromData(Data(bytes) as CFData))
    return try #require(NSFont(descriptor: descriptor as NSFontDescriptor, size: 12))
}
