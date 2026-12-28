import Foundation
import PluginKit
import Testing
@testable import TTYrantUI

@MainActor
struct PluginUsageRowsTests {
    private let now = Date(timeIntervalSince1970: 1_798_372_800)
    private let zone = TimeZone(identifier: "UTC")!

    private func rows(_ usage: PluginUsage) -> [String] {
        // The space before AM and PM is a narrow one.
        (PluginUsageRows.lastHour(usage) + PluginUsageRows.rows(usage, at: now, in: zone)).map { "\($0.label): \($0.text)".replacingOccurrences(of: "\u{202F}", with: " ") }
    }

    @Test func theNumbersAreShown() {
        let usage = PluginUsage(
            started: now - 3 * 3600, sinceStart: 1204, lastHour: 62,
            purposes: [.init(name: "Pull requests", count: 41), .init(name: "Tickets", count: 21)],
            accounts: [
                .init(name: "One", lastHour: 61, quota: .init(limit: 5000, remaining: 4812, resets: now + 1200, unit: "points")),
                .init(name: "Two", lastHour: 1, quota: .init(limit: 5000, remaining: 0, resets: now - 1, unit: "points")),
            ])
        #expect(rows(usage) == [
            "Pull requests: 41", "Tickets: 21", "Total: 62", "Requests since 9:00 AM: 1,204",
            "Limit for One: 61 requests in the last hour\n4,812 of 5,000 points left until 12:20 PM", "Two: 1 request in the last hour",
        ])
    }

    @Test func oneThatHasAskedNothingSaysSo() {
        #expect(rows(PluginUsage(started: now - 24 * 3600)) == [
            "Total: 0", "Requests since Dec 26 at 12:00 PM: 0",
        ])
    }

    @Test func aSingleSignInDoesNotRepeatTheTotal() {
        let quota = PluginUsage.Quota(limit: 5000, remaining: 4937, resets: now + 60, unit: "points")
        #expect(rows(PluginUsage(started: now, lastHour: 6, accounts: [.init(name: "One", lastHour: 6, quota: quota)])).suffix(1)
            == ["Limit for One: 4,937 of 5,000 points left until 12:01 PM"])
        #expect(rows(PluginUsage(started: now, lastHour: 6, accounts: [.init(name: "One", lastHour: 6)])).count == 2)
    }

    /// All rows are built at once, and a plugin may send any number of them.
    @Test func whatIsBeyondTheFirstOnesIsSummedUp() {
        func usage(_ purposes: Int, _ accounts: Int, count: Int = 2) -> PluginUsage {
            PluginUsage(
                started: now, purposes: (0..<purposes).map { .init(name: "P\($0)", count: count) },
                accounts: (0..<accounts).map { .init(name: "A\($0)", lastHour: count) })
        }
        let many = usage(5000, 3000)
        #expect(PluginUsageRows.lastHour(many).count == 22)
        #expect(PluginUsageRows.lastHour(many)[19...20].map { "\($0.label): \($0.text)" } == ["P19: 2", "Other: 9,960"])
        #expect(PluginUsageRows.rows(many, at: now, in: zone).count == 12)
        #expect(PluginUsageRows.rows(many, at: now, in: zone).last == .init(label: "Other sign-ins", text: "5,980 requests in the last hour"))
        // Just as many as there is room for need no such row.
        #expect(PluginUsageRows.lastHour(usage(20, 10)).count == 21)
        #expect(PluginUsageRows.rows(usage(20, 10), at: now, in: zone).count == 11)
        // The numbers are the plugin's, whatever they are.
        #expect(PluginUsageRows.lastHour(usage(22, 0, count: .max))[20].text == Int.max.formatted(.number.locale(Locale(identifier: "en_US"))))
    }

    @Test func theUsersLimitIsToldOfWhileItHolds() {
        #expect(PluginUsageRows.pause(PluginUsage(started: now, pausedUntil: now + 1), at: now) == now + 1)
        #expect(PluginUsageRows.pause(PluginUsage(started: now, pausedUntil: now), at: now) == nil)
    }
}
