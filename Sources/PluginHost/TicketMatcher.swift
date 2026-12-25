import Foundation

/// Finds what looks like a plugin's tickets in a text.
///
/// Its limits stop a careless pattern from sending a plugin most of what the
/// user types, or from holding up the app.
public struct TicketMatcher: Sendable {
    /// Why a pattern is not used.
    public enum Refusal: Equatable, Sendable {
        case matchesTooMuch
        case tooSlow
        case invalid
    }

    /// What was found in one text.
    public struct Found: Equatable, Sendable {
        /// In the order they are in the text, each once.
        public var matches: [String] = []
        /// The labels of the patterns that found them, each once.
        public var labels: [String] = []
        /// The labels of the patterns that ran out of time, whose matches are left out.
        public var tooSlow: [String] = []
    }

    static let longestMatch = 200
    static let mostMatches = 20

    /// By the pattern's place in the manifest.
    public private(set) var refusals: [Int: Refusal] = [:]
    private var usable: [(pattern: TicketPattern, expression: NSRegularExpression)] = []

    /// Tries each pattern on ordinary text first, which takes a moment: not
    /// for the main thread. One with a blank that has no value is off.
    public init(_ patterns: [TicketPattern], blanks: [String: [String]] = [:]) {
        for (index, pattern) in patterns.enumerated() {
            do {
                guard let expression = try pattern.filled(with: blanks) else { continue }
                if let refusal = Self.refusal(of: expression) {
                    refusals[index] = refusal
                } else {
                    usable.append((pattern, expression))
                }
            } catch {
                refusals[index] = .invalid
            }
        }
    }

    /// Not for the main thread: each pattern can take up to the time limit,
    /// in processor time, which is longer on the clock when the Mac is busy.
    public func find(in text: String, at place: TicketPattern.Place, timeLimit: Duration = .milliseconds(250)) -> Found {
        var found = Found()
        var hits: [(range: NSRange, label: String)] = []
        let whole = text as NSString
        for (pattern, expression) in usable where pattern.places.contains(place) {
            let hasGroup = pattern.expression.contains("(?<ticket>")
            var own: [NSRange] = []
            var texts: Set<String> = []
            let finished = Self.search(expression, in: text, until: Self.threadTime() + timeLimit) { result in
                let range = hasGroup ? result.range(withName: "ticket") : result.range
                guard range.location != NSNotFound, (1...Self.longestMatch).contains(range.length) else { return true }
                let match = whole.substring(with: range)
                guard !match.contains(where: \.isWhitespace) else { return true }
                if texts.insert(match).inserted { own.append(range) }
                return texts.count < Self.mostMatches
            }
            if finished { hits += own.map { ($0, pattern.label) } } else { found.tooSlow.append(pattern.label) }
        }
        // Of two that overlap, such as a number with its repository and the number alone, the longer one is meant.
        var kept: [(range: NSRange, label: String)] = []
        for hit in hits.sorted(by: { ($1.range.length, $0.range.location) < ($0.range.length, $1.range.location) })
        where !kept.contains(where: { NSIntersectionRange($0.range, hit.range).length > 0 }) {
            kept.append(hit)
        }
        for hit in kept.sorted(by: { $0.range.location < $1.range.location }) {
            let match = whole.substring(with: hit.range)
            guard found.matches.count < Self.mostMatches, !found.matches.contains(match) else { continue }
            found.matches.append(match)
            if !found.labels.contains(hit.label) { found.labels.append(hit.label) }
        }
        return found
    }

    /// The processor time this thread has used. Unlike the clock, it stands
    /// still while the thread waits for its turn on a busy Mac, so a quick
    /// pattern does not count as slow.
    static func threadTime() -> Duration {
        .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
    }

    /// Calls `each` with every match until it returns false. False when time
    /// ran out: `deadline` is in this thread's `threadTime()`.
    static func search(
        _ expression: NSRegularExpression, in text: String, until deadline: Duration,
        each: (NSTextCheckingResult) -> Bool
    ) -> Bool {
        var finished = true
        // Without `reportProgress` a slow match could not be stopped while it runs.
        expression.enumerateMatches(
            in: text, options: .reportProgress, range: NSRange(location: 0, length: (text as NSString).length)
        ) { result, flags, stop in
            if flags.contains(.internalError) || threadTime() > deadline {
                finished = false
                stop.pointee = true
            } else if let result, !each(result) {
                stop.pointee = true
            }
        }
        return finished
    }

    // MARK: Trying a pattern

    /// How often a pattern may match the sample, taken whole, by line or by word.
    static let mostInSample = 10

    private static func refusal(of expression: NSRegularExpression) -> Refusal? {
        let deadline = threadTime() + .seconds(1)
        // An anchored pattern matches the whole text at most once, but could still match any line or word.
        for pieces in [[sample], sampleLines, sampleWords] {
            var count = 0
            for piece in pieces {
                let finished = search(expression, in: piece, until: deadline) { _ in
                    count += 1
                    return count <= mostInSample
                }
                guard finished else { return .tooSlow }
                guard count <= mostInSample else { return .matchesTooMuch }
            }
        }
        return nil
    }

    private static let sampleLines = sample.split(separator: "\n").map(String.init)
    private static let sampleWords = sample.split(whereSeparator: \.isWhitespace).map(String.init)

    /// The kind of thing people type and paste to an agent. It names no ticket.
    static let sample = """
        Can you look at why the login page is slow? It takes about 3 seconds on my machine, and it was fine last week.
        I think it started after we moved to the new session store, but I am not sure. Please check before you change anything.
        Rename the helper, run the tests again and tell me what failed. Don't touch the migrations; Dana is working on those.
        The file has to be saved as UTF-8, and the checksum is SHA-256. We support macOS 14.0 and later, on arm64 and x86_64.
        Let's go with option 2. Also, make the button 24 pixels high and use #1a2b3c for the border.
        fix the typo in README.md line 12, then commit it with a short message
        See https://example.com/docs/getting-started?lang=en for how the API is meant to be used.

        import Foundation

        struct Session: Codable {
            let id: UUID
            var name = "untitled"
            var expires: Date?

            func isValid(at now: Date = .now) -> Bool {
                guard let expires else { return true }
                return expires > now && !name.isEmpty
            }
        }

        const total = items.filter((item) => item.price > 0).reduce((sum, item) => sum + item.price, 0);
        if (total >= 100 || user.isAdmin) { applyDiscount(total * 0.9); }

        def load(path):
            with open(path, encoding="utf-8") as file:
                return [line.strip() for line in file if not line.startswith("#")]

        SELECT u.id, u.email, COUNT(*) AS orders FROM users u JOIN orders o ON o.user_id = u.id
        WHERE o.created_at > '2024-01-31' GROUP BY u.id, u.email HAVING COUNT(*) > 5 LIMIT 50;

        $ git log --oneline -3
        9f2c1ab Read the settings before the window opens
        $ curl -sS -X POST http://localhost:8080/api/v1/items -d '{"name": "test", "count": 2}'
        error: cannot find 'expires' in scope (Sources/App/Session.swift:18:15)
        2024-05-06T10:11:12.345Z WARN pool-1-thread-7 Connection reset by peer (attempt 2 of 5)
        TypeError: Cannot read properties of undefined (reading 'length') at Object.<anonymous> (/app/index.js:42:7)
        """
}
