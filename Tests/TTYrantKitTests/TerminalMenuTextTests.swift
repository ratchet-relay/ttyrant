import Contacts
import Foundation
import Testing
@testable import TTYrantKit

struct TerminalMenuTextTests {
    @Test func aManPageIsForOneWordThatIsSafeToType() {
        #expect(ManPage.command(for: "ls") == "man ls")
        #expect(ManPage.command(for: " git-commit\n") == "man git-commit")
        #expect(ManPage.command(for: "File::Find") == "man File::Find")
        for text in ["", " ", "ls -la", "-k", "a;b", "$(x)", "`x`", "a/b", "a\nb", "42", "x|y", "~"] {
            #expect(ManPage.command(for: text) == nil, "\(text)")
        }
    }

    @Test func aSearchCarriesTheTextWhole() {
        #expect(WebSearch.url(for: " c++ a&b\n 100% é ")?.absoluteString
            == "https://www.google.com/search?q=c%2B%2B%20a%26b%20100%25%20%C3%A9")
        #expect(WebSearch.url(for: " \n") == nil)
        #expect(WebSearch.url(for: String(repeating: "a", count: 301)) == nil)
    }

    @Test func aContactCardHoldsTheEmail() throws {
        let file = try ContactCard.write(email: "jo.b+x@example.com")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let contacts = try CNContactVCardSerialization.contacts(with: Data(contentsOf: file))
        #expect(contacts.count == 1)
        #expect(contacts.first?.emailAddresses.map { $0.value as String } == ["jo.b+x@example.com"])
    }
}
