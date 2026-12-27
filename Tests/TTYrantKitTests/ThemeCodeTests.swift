import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ThemeCodeTests {
    @Test func aKindWithoutAColorFollowsOneOfTheSixteen() {
        for theme in Theme.builtIns {
            for colors in [theme.dark, theme.light] {
                #expect(colors.code.isEmpty && colors.codeStyles.isEmpty)
                for kind in CodeToken.Kind.allCases where kind != .keyword && kind != .parameter {
                    #expect(colors.codeColor(of: kind) == colors.palette[kind.followed])
                }
                // These two are moved only as far as it takes to read them.
                let background = RGB(hex: colors.background)!
                for kind in [CodeToken.Kind.keyword, .parameter] {
                    let color = RGB(hex: colors.codeColor(of: kind))!
                    #expect(color.contrast(with: background) >= 3, "\(theme.name) \(kind)")
                    if RGB(hex: colors.palette[kind.followed])!.contrast(with: background) >= 3 {
                        #expect(color.hex == colors.palette[kind.followed])
                    }
                }
            }
        }
        // A keyword and where a value goes in are told apart.
        #expect(CodeToken.Kind.keyword.followed != CodeToken.Kind.parameter.followed)
    }

    @Test func stylesAreWordsWithSpacesBetween() {
        #expect(CodeStyle(words: "") == [])
        #expect(CodeStyle(words: "bold  italic") == [.bold, .italic])
        #expect(CodeStyle(words: "bold wide") == nil)
        #expect(CodeStyle([.strikethrough, .italic, .underline, .bold]).words == "italic bold underline strikethrough")
    }

    @Test func aThemesFileKeepsItsCodeColorsAndStyles() throws {
        var theme = Theme.standard.copy(id: "sea", name: "Sea")
        theme.dark.code = [.keyword: "#ca9ee6", .command: "#8caaee", .typeName: "#e5c890"]
        theme.dark.codeStyles = [.comment: [.italic, .bold]]
        let encoded = try #require(theme.encoded())
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(text.contains(##""function" : "#8caaee""##) && text.contains(##""type" : "#e5c890""##))
        #expect(text.contains(#""comment" : "italic bold""#))
        #expect(try Theme.read(encoded, id: "sea").get() == theme)
        #expect(try Theme(json: theme.exported(), fileName: "file") == theme.copy(id: "", name: "Sea"))
        #expect(theme.isSet(.keyword, in: \.dark) && !theme.isSet(.keyword, in: \.light) && !theme.isSet(.string, in: \.dark))
        theme.reset(.keyword, in: \.dark)
        #expect(theme.dark.code[.keyword] == nil)
    }

    @Test func aBuiltInThemesFileHoldsOnlyTheChangedCode() throws {
        var theme = Theme.standard
        theme.light.code[.string] = "#123456"
        theme.light.codeStyles[.keyword] = .bold
        let encoded = try #require(theme.encoded())
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: [String: [String: String]]])
        #expect(object == ["light": ["code": ["string": "#123456"], "codeStyles": ["keyword": "bold"]]])
        #expect(try Theme.read(encoded, id: "soft").get() == theme)
    }

    @Test func aMistakeInTheCodeOfAFileIsSaid() {
        for (entry, reason) in [
            (#""code": 1"#, "dark.code must be an object with colors."),
            (#""code": {"keyword": "blue"}"#, ##"dark.code.keyword must be a color such as "#1e1e1e"."##),
            (#""codeStyles": []"#, "dark.codeStyles must be an object with styles."),
            (#""codeStyles": {"comment": "slanted"}"#, "dark.codeStyles.comment must be styles such as \"italic bold\"."),
        ] {
            let result = Theme.read(Data("{\"dark\": {\(entry)}}".utf8), id: "soft")
            #expect(throws: Theme.FileProblem(id: "soft", reason: reason)) { try result.get() }
        }
    }
}
