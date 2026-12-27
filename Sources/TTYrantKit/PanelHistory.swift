/// What came of taking a panel to a place.
public enum PanelStep: Sendable {
    case went
    /// The place is gone, or the panel is there already.
    case gone
    /// It is a place of something the panel does not show now, such as another agent.
    case notOnShow
}

/// Where a window's panes and side panels have been, for going back and forward
/// through all of them. The panes count as one more panel. It keeps moves and
/// not places: with several panels on show, a place gone back to may be on
/// screen already, while a move undone always changes something. What a place
/// is, only its panel knows.
///
/// Each move also keeps which panels were on show on either side of it, as
/// they were when that side was left.
public struct PanelHistory<Place: Equatable> {
    public struct Move: Equatable {
        public let panel: String
        public internal(set) var from: Place
        public internal(set) var to: Place
        /// The panels on show before the move and after it. Nil when not known.
        public internal(set) var before: ShownPanels?
        public internal(set) var after: ShownPanels?

        func goes(from: Place, to: Place, in panel: String) -> Bool {
            self.panel == panel && self.from == from && self.to == to
        }
    }

    public typealias ShownPanels = [DockPlace: String]

    /// How many moves are kept; the oldest go first.
    public static var limit: Int { 200 }

    public private(set) var moves: [Move] = []
    /// How many of the moves are behind; the rest are ahead.
    public private(set) var position = 0
    /// Where each panel is, as far as the history knows.
    private var places: [String: Place] = [:]

    public init() {}

    public var canGoBack: Bool { position > 0 }
    public var canGoForward: Bool { position < moves.count }

    /// Where a panel is, as far as the history knows.
    public func place(in panel: String) -> Place? { places[panel] }

    /// Corrects where a panel is. This is no move.
    public mutating func settle(at place: Place, in panel: String) { places[panel] = place }

    /// Whether a place is where a panel's last move was from, or where its
    /// next one goes.
    public func isNextTo(_ place: Place, in panel: String) -> Bool {
        moves[..<position].last { $0.panel == panel }?.from == place
            || moves[position...].first { $0.panel == panel }?.to == place
    }

    /// Notes that a panel got somewhere by no move of the user's, before it
    /// goes on from there. Going back undoes that first, and what was ahead
    /// stays ahead, now from the new place. `shown` is what was on show when
    /// the place before was left.
    public mutating func step(to place: Place, in panel: String, showing shown: ShownPanels? = nil) {
        guard let from = places.updateValue(place, forKey: panel), from != place else { return }
        leave(showing: shown)
        if let next = moves[position...].firstIndex(where: { $0.panel == panel }) {
            moves[next].from = place
            if moves[next].to == place { moves.remove(at: next) }
        }
        insertBehind(Move(panel: panel, from: from, to: place, before: shown))
    }

    /// Takes the places that are gone out of a panel's moves: the moves to one
    /// and on from it become one move. `now` is where the panel is, which
    /// takes the place of one that went while the panel was there.
    public mutating func forget(placesIn panel: String, nowAt now: Place, where isGone: (Place) -> Bool) {
        guard places[panel].map(isGone) == true
            || moves.contains(where: { $0.panel == panel && (isGone($0.from) || isGone($0.to)) })
        else { return }
        var kept: [Move] = []
        var behind = 0
        // A move to a place that is gone, until it is known where it goes instead.
        var open: Move?
        func close(at place: Place) {
            if var move = open, move.from != place {
                move.to = place
                move.after = nil
                kept.append(move)
            }
            open = nil
        }
        for index in 0...moves.count {
            if index == position {
                close(at: now)
                behind = kept.count
            }
            guard index < moves.count else { break }
            var move = moves[index]
            guard move.panel == panel else {
                kept.append(move)
                continue
            }
            if !isGone(move.from) {
                close(at: move.from)
            } else if let before = open {
                (move.from, move.before) = (before.from, before.before)
                open = nil
            } else if index >= position {
                move.from = now
            } else {
                // It was where the panel started.
                continue
            }
            if isGone(move.to) { open = move } else if move.from != move.to { kept.append(move) }
        }
        moves = kept
        position = behind
        if places[panel].map(isGone) == true { places[panel] = now }
    }

    /// Notes which panels are on show as the place the window is at is left.
    public mutating func leave(showing shown: ShownPanels?) {
        guard let shown else { return }
        if canGoBack { moves[position - 1].after = shown }
        if canGoForward { moves[position].before = shown }
    }

    /// Notes that a panel went somewhere. The first place of a panel is only
    /// where it starts. Going where it is already changes nothing; going
    /// anywhere else drops what was ahead. `shown` is what was on show before.
    public mutating func visit(_ place: Place, in panel: String, showing shown: ShownPanels? = nil) {
        if let from = places.updateValue(place, forKey: panel) {
            add(Move(panel: panel, from: from, to: place, before: shown))
        }
    }

    /// Notes a move of a panel that can be in several places at once, and so
    /// says itself where the move is from. One that takes back the last move
    /// is that move undone, and can be made again as after `goBack`.
    public mutating func move(from: Place, to: Place, in panel: String, showing shown: ShownPanels? = nil) {
        places[panel] = to
        if canGoBack, moves[position - 1].goes(from: to, to: from, in: panel) {
            leave(showing: shown)
            position -= 1
        } else {
            add(Move(panel: panel, from: from, to: to, before: shown))
        }
    }

    /// Notes a move that was not the user's, such as a page put back after a
    /// launch. It is the last one behind, so going back undoes it first, and
    /// what was ahead stays ahead.
    public mutating func noteBehind(from: Place, to: Place, in panel: String) {
        guard from != to else { return }
        insertBehind(Move(panel: panel, from: from, to: to))
    }

    private mutating func insertBehind(_ move: Move) {
        moves.insert(move, at: position)
        position += 1
        if moves.count > Self.limit {
            moves.removeFirst()
            position -= 1
        }
    }

    private mutating func add(_ move: Move) {
        guard move.from != move.to else { return }
        leave(showing: move.before)
        moves.removeSubrange(position...)
        moves.append(move)
        if moves.count > Self.limit { moves.removeFirst(moves.count - Self.limit) }
        position = moves.count
    }

    /// Undoes the last move that can be undone, passing over the others. Those
    /// of what is not on show stay behind, to be undone once it is.
    /// `go` also gets the panels that were on show there.
    /// False when there was none, and then nothing has changed.
    @discardableResult
    public mutating func goBack(_ go: (_ panel: String, _ place: Place, _ shown: ShownPanels?) -> PanelStep) -> Bool {
        var waiting: [Move] = []
        var ahead: [Move] = []
        for index in moves.indices[..<position].reversed() {
            let move = moves[index]
            switch go(move.panel, move.from, move.before) {
            case .notOnShow:
                waiting.insert(move, at: 0)
            case .gone:
                ahead.insert(move, at: 0)
            case .went:
                places[move.panel] = move.from
                moves.replaceSubrange(index..<position, with: waiting + [move] + ahead)
                position = index + waiting.count
                return true
            }
        }
        return false
    }

    /// Makes the next move that can be made again, as `goBack` undoes one.
    @discardableResult
    public mutating func goForward(_ go: (_ panel: String, _ place: Place, _ shown: ShownPanels?) -> PanelStep) -> Bool {
        var waiting: [Move] = []
        var behind: [Move] = []
        for index in moves.indices[position...] {
            let move = moves[index]
            switch go(move.panel, move.to, move.after) {
            case .notOnShow:
                waiting.append(move)
            case .gone:
                behind.append(move)
            case .went:
                places[move.panel] = move.to
                moves.replaceSubrange(position...index, with: behind + [move] + waiting)
                position += behind.count + 1
                return true
            }
        }
        return false
    }

    /// Drops the moves of what will never be on show again.
    public mutating func forget(where isGone: (Move) -> Bool) {
        position -= moves[..<position].count(where: isGone)
        moves.removeAll(where: isGone)
    }
}
