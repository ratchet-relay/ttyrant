import PluginKit
import SwiftUI

/// What a plugin has asked of its platform, in the plugin's own numbers.
struct PluginUsageRows: View {
    let usage: PluginUsage

    var body: some View {
        Section("Usage") {
            ForEach(Self.rows(usage), id: \.label) { row in
                LabeledContent(row.label) {
                    Text(row.text).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            }
            if let date = Self.pause(usage) {
                Text("Your limit is reached. The plugin checks by itself again at \(Self.time(date)).")
            }
        }
    }

    struct Row: Equatable {
        var label: String
        var text: String
    }

    /// `now` is for the tests, as is the time zone.
    static func rows(_ usage: PluginUsage, at now: Date = Date(), in zone: TimeZone = .current) -> [Row] {
        var rows = [Row(label: "Last hour", text: requests(usage.lastHour))]
        if !usage.purposes.isEmpty {
            let purposes = usage.purposes.prefix(20).map { "\(name($0.name)) \($0.count.formatted(.number.locale(english)))" }
            rows.append(Row(label: "Used for", text: purposes.joined(separator: ", ")))
        }
        rows.append(Row(
            label: "Since the plugin started, \(time(Date(timeIntervalSince1970: usage.started), at: now, in: zone))",
            text: requests(usage.sinceStart)))
        for account in usage.accounts.prefix(10) {
            var text = "\(requests(account.lastHour)) in the last hour"
            // One that has started over since says nothing of now.
            if let quota = account.quota, quota.resets > now.timeIntervalSince1970 {
                let (left, limit) = (quota.remaining.formatted(.number.locale(english)), quota.limit.formatted(.number.locale(english)))
                text += "\n\(left) of \(limit) \(name(quota.unit)) left until \(time(Date(timeIntervalSince1970: quota.resets), at: now, in: zone))"
            }
            rows.append(Row(label: name(account.name), text: text))
        }
        return rows
    }

    static func pause(_ usage: PluginUsage, at now: Date = Date()) -> Date? {
        usage.pausedUntil.map(Date.init(timeIntervalSince1970:)).flatMap { $0 > now ? $0 : nil }
    }

    private static let english = Locale(identifier: "en_US")

    private static func requests(_ count: Int) -> String {
        count == 1 ? "1 request" : "\(count.formatted(.number.locale(english))) requests"
    }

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
