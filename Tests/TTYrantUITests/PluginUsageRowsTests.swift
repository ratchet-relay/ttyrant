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
        PluginUsageRows.rows(usage, at: now, in: zone).map { "\($0.label): \($0.text)".replacingOccurrences(of: "\u{202F}", with: " ") }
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
            "Last hour: 62 requests", "Used for: Pull requests 41, Tickets 21", "Since the plugin started, 9:00 AM: 1,204 requests",
            "One: 61 requests in the last hour\n4,812 of 5,000 points left until 12:20 PM", "Two: 1 request in the last hour",
        ])
    }

    @Test func oneThatHasAskedNothingSaysSo() {
        #expect(rows(PluginUsage(started: now - 24 * 3600)) == [
            "Last hour: 0 requests", "Since the plugin started, Dec 26 at 12:00 PM: 0 requests",
        ])
    }

    @Test func theUsersLimitIsToldOfWhileItHolds() {
        #expect(PluginUsageRows.pause(PluginUsage(started: now, pausedUntil: now + 1), at: now) == now + 1)
        #expect(PluginUsageRows.pause(PluginUsage(started: now, pausedUntil: now), at: now) == nil)
    }
}
