import Foundation

/// The tokens each session used and the time it took, by day. It outlasts
/// the transcripts it was read from, which Claude Code deletes once they are
/// `cleanupPeriodDays` old, 30 unless the user has set it.
public struct UsageIndex: Codable, Equatable, Sendable {
    public struct Tokens: Codable, Equatable, Sendable {
        /// Everything, the subagents' share too.
        public var total = TokenUsage()
        public var subagents = TokenUsage()

        public init() {}
    }

    /// One session's day.
    public struct Entry: Codable, Equatable, Sendable {
        /// By the id of the model; empty for a reply that names none.
        public var tokens: [String: Tokens] = [:]
        /// Nil when the session did not run in this app that day.
        public var time: SessionTime?

        public init() {}
    }

    /// How far a transcript has been read.
    struct Mark: Codable, Equatable, Sendable {
        /// Where the lines read end.
        var offset: UInt64 = 0
        /// The id of its first reply.
        var first: String?
        /// The latest timestamp of a reply read.
        var last: String?
        /// The transcripts read before this one that hold some of its
        /// replies: a fork starts with a copy of what it was forked from.
        var copies: [String]?
        /// The transcript was written over and is being read again: replies
        /// up to this timestamp were counted the first time.
        var countedThrough: String?
        /// The latest replies, as they were counted: more records of them
        /// may follow.
        var recent: [Counted] = []

        struct Counted: Codable, Equatable, Sendable {
            var id: String
            var day: String
            var model: String
            var usage: TokenUsage
        }

        static let recentLimit = 2
    }

    /// By day, as `2026-12-23` where the user was, then by session.
    public internal(set) var days: [String: [String: Entry]] = [:]
    /// The folder each session was started in.
    public internal(set) var projects: [String: String] = [:]
    /// By the transcript's path.
    var files: [String: Mark] = [:]

    public init() {}

    public static let format = FileFormat(name: "usage by day")

    static func day(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    mutating func add(_ time: SessionTime, session: String, directory: String?, day: String) {
        // Only until the transcript says where the session was started.
        if projects[session] == nil { projects[session] = directory }
        days[day, default: [:]][session, default: Entry()].time.add(time)
    }

    /// Adds a span to the days it ran through.
    mutating func add(_ span: SessionClock.Span, in zone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var end = span.ended
        var left = span.seconds
        while left > 0 {
            // The midnight before `end`, a moment earlier so that an end at midnight is the day before's.
            let moment = end.addingTimeInterval(-0.001)
            let midnight = calendar.startOfDay(for: moment)
            let part = min(left, max(end.timeIntervalSince(midnight), 0.001))
            var time = SessionTime()
            switch span.kind {
            case .working: time.working = part
            case .blocked: time.blocked = part
            case .done: time.done = part
            }
            add(time, session: span.session, directory: span.directory, day: Self.day(moment, in: zone))
            left -= part
            end = end.addingTimeInterval(-part)
        }
    }

    /// Adds the times in `other`, noted before this was loaded.
    mutating func add(timesIn other: UsageIndex) {
        for (day, sessions) in other.days {
            for (session, entry) in sessions {
                guard let time = entry.time else { continue }
                add(time, session: session, directory: other.projects[session], day: day)
            }
        }
    }

    mutating func add(_ usage: TokenUsage, model: String, day: String, session: String, isSubagent: Bool) {
        var tokens = days[day]?[session]?.tokens[model] ?? Tokens()
        tokens.total = tokens.total + usage
        if isSubagent { tokens.subagents = tokens.subagents + usage }
        days[day, default: [:]][session, default: Entry()].tokens[model] = tokens
    }

    /// Counts one record of a reply, unless `copied` holds the reply.
    mutating func count(
        _ record: ReplyRecord, session: String, isSubagent: Bool, mark: inout Mark, copied: Set<String>,
        in zone: TimeZone = .current
    ) {
        guard let reply = record.reply, let timestamp = record.timestamp, !copied.contains(reply.id) else { return }
        if let through = mark.countedThrough, timestamp <= through { return }
        // Older transcripts hold the subagents' replies among the session's.
        let isSubagent = isSubagent || record.isSidechain
        if let place = mark.recent.lastIndex(where: { $0.id == reply.id }) {
            let was = mark.recent[place]
            let usage = was.usage.largest(reply.usage)
            if usage != was.usage {
                add(usage - was.usage, model: was.model, day: was.day, session: session, isSubagent: isSubagent)
                mark.recent[place].usage = usage
            }
        } else {
            guard let date = Self.date(timestamp) else { return }
            let counted = Mark.Counted(
                id: reply.id, day: Self.day(date, in: zone), model: reply.model ?? "", usage: reply.usage)
            add(counted.usage, model: counted.model, day: counted.day, session: session, isSubagent: isSubagent)
            mark.recent.append(counted)
            if mark.recent.count > Mark.recentLimit { mark.recent.removeFirst() }
        }
        mark.last = max(mark.last ?? "", timestamp)
    }

    private static func date(_ timestamp: String) -> Date? {
        (try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(timestamp, strategy: .iso8601))
    }
}

extension SessionTime? {
    fileprivate mutating func add(_ time: SessionTime) {
        var sum = self ?? SessionTime()
        sum += time
        self = sum
    }
}
