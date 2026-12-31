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

    @Test(.enabled(if: NSFontManager.shared.availableFontFamilies.contains("Ayuthaya")))
    func aFontWithOneWidthIsListedWithoutTheFlag() throws {
        let font = try #require(NSFont(descriptor: NSFontDescriptor().withFamily("Ayuthaya"), size: 12))
        #expect(!font.isFixedPitch)
        #expect(Appearance.monospacedFamilies.contains("Ayuthaya"))
    }

    @Test func proportionalAndMissingFontsAreNotListed() {
        #expect(!Appearance.monospacedFamilies.contains("Helvetica"))
        #expect(!Appearance.isMonospaced(family: "Helvetica"))
        #expect(!Appearance.isMonospaced(family: "No Such Font"))
    }
}
