// TTYrant: this file is ours, not upstream's. See VENDORED.md.
#if !SWIFTTERM_EMBEDDED
#if os(macOS)
import AppKit

/// Holds a trackpad gesture to one axis, so that a slightly slanted scroll up
/// or down does not move sideways, nor the other way around.
struct WheelAxisLock {
    enum Axis {
        case vertical
        case sideways
    }

    /// Points of travel before the axis is picked. The first event of a gesture
    /// is often a single point in either direction.
    static let decidingTravel: CGFloat = 4

    private var axis: Axis?
    private var travel = CGSize.zero

    mutating func reset() {
        axis = nil
        travel = .zero
    }

    /// The axis of the event and the distance to scroll along it, or nil while
    /// the gesture has not gone far enough to tell. What was held back until
    /// then is part of the first distance returned.
    mutating func take(_ delta: CGSize, inGesture: Bool) -> (axis: Axis, distance: CGFloat)? {
        guard inGesture else {
            // A wheel notch stands on its own.
            reset()
            let axis = Self.longer(of: delta)
            return (axis, Self.distance(of: delta, along: axis))
        }
        if let axis {
            return (axis, Self.distance(of: delta, along: axis))
        }
        travel.width += delta.width
        travel.height += delta.height
        guard max(abs(travel.width), abs(travel.height)) >= Self.decidingTravel else { return nil }
        let picked = Self.longer(of: travel)
        axis = picked
        return (picked, Self.distance(of: travel, along: picked))
    }

    private static func longer(of delta: CGSize) -> Axis {
        abs(delta.width) > abs(delta.height) ? .sideways : .vertical
    }

    private static func distance(of delta: CGSize, along axis: Axis) -> CGFloat {
        axis == .sideways ? delta.width : delta.height
    }
}
#endif
#endif
