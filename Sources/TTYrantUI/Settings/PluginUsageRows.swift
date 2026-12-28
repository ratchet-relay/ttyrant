import PluginKit
import SwiftUI

/// What a plugin has asked of its platform, in the plugin's own numbers.
struct PluginUsageRows: View {
    let usage: PluginUsage

    var body: some View {
        Section("Requests in the last hour") {
            list(Self.lastHour(usage))
            if let date = Self.pause(usage) {
                Text("Your limit is reached. Automatic updates resume at \(Self.time(date)).")
            }
        }
        Section { list(Self.rows(usage)) }
    }

    private func list(_ rows: [Row]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            LabeledContent(row.label) {
                Text(row.text).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
    }

    struct Row: Equatable {
        var label: String
        var text: String
    }

    /// How many get a row of their own. The page builds all rows at once,
    /// and a plugin may send any number.
    private static let mostPurposes = 20
    private static let mostAccounts = 10

    /// A plugin's numbers can be too large to add up.
    private static func sum(_ counts: [Int]) -> Int {
        counts.reduce(0) { sum, count in
            let (result, isTooLarge) = sum.addingReportingOverflow(count)
            return isTooLarge ? .max : result
        }
    }

    /// What they were for, each in the plugin's words, and how many in all.
    static func lastHour(_ usage: PluginUsage) -> [Row] {
        var rows = usage.purposes.prefix(mostPurposes).map { Row(label: name($0.name), text: count($0.count)) }
        let others = usage.purposes.dropFirst(mostPurposes)
        if !others.isEmpty { rows.append(Row(label: "Other", text: count(sum(others.map(\.count))))) }
        return rows + [Row(label: "Total", text: count(usage.lastHour))]
    }

    /// `now` is for the tests, as is the time zone.
    static func rows(_ usage: PluginUsage, at now: Date = Date(), in zone: TimeZone = .current) -> [Row] {
        var rows = [Row(
            label: "Requests since \(time(Date(timeIntervalSince1970: usage.started), at: now, in: zone))", text: count(usage.sinceStart))]
        for account in usage.accounts.prefix(mostAccounts) {
            // With a single sign-in they are the total.
            var lines = usage.accounts.count > 1 ? ["\(requests(account.lastHour)) in the last hour"] : []
            var label = name(account.name)
            // One that has started over since says nothing of now.
            if let quota = account.quota, quota.resets > now.timeIntervalSince1970 {
                label = "Limit for \(label)"
                lines.append("\(count(quota.remaining)) of \(count(quota.limit)) \(name(quota.unit)) left until \(time(Date(timeIntervalSince1970: quota.resets), at: now, in: zone))")
            }
            if !lines.isEmpty { rows.append(Row(label: label, text: lines.joined(separator: "\n"))) }
        }
        let others = usage.accounts.dropFirst(mostAccounts)
        if !others.isEmpty {
            rows.append(Row(label: "Other sign-ins", text: "\(requests(sum(others.map(\.lastHour)))) in the last hour"))
        }
        return rows
    }

    static func pause(_ usage: PluginUsage, at now: Date = Date()) -> Date? {
        usage.pausedUntil.map(Date.init(timeIntervalSince1970:)).flatMap { $0 > now ? $0 : nil }
    }

    private static let english = Locale(identifier: "en_US")

    private static func requests(_ count: Int) -> String {
        count == 1 ? "1 request" : "\(self.count(count)) requests"
    }

    private static func count(_ count: Int) -> String { count.formatted(.number.locale(english)) }

    /// A plugin's words are its own, but not at any length.
    private static func name(_ text: String) -> String { String(text.prefix(60)) }

    /// With the day when it is another.
    static func time(_ date: Date, at now: Date = Date(), in zone: TimeZone = .current) -> String {
        var calendar = Calendar.current
        calendar.timeZone = zone
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: english, timeZone: zone)
        if !calendar.isDate(date, inSameDayAs: now) { style = style.month(.abbreviated).day() }
        return date.formatted(style)
    }
}
