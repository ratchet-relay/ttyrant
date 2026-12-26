import AppKit
import SwiftUI
import TTYrantKit

extension AgentTicket.Progress {
    /// Gray for what waits, blue for what is worked on, green for what is over.
    @MainActor var nsColor: NSColor {
        let isLight = ChromeColors.shared.isLight
        return switch self {
        case .toDo: NSColor.ink(0.68)
        case .inProgress:
            isLight ? NSColor(srgbRed: 0.1, green: 0.38, blue: 0.82, alpha: 1) : NSColor(srgbRed: 0.42, green: 0.66, blue: 1, alpha: 1)
        case .done:
            isLight ? NSColor(srgbRed: 0.15, green: 0.5, blue: 0.2, alpha: 1) : NSColor(srgbRed: 0.5, green: 0.8, blue: 0.4, alpha: 1)
        }
    }

    @MainActor var color: Color { Color(nsColor: nsColor) }

    /// The same three in a menu, which follows the system's appearance and not the app's theme.
    fileprivate var menuColor: NSColor {
        switch self {
        case .toDo: .secondaryLabelColor
        case .inProgress: .systemBlue
        case .done: .systemGreen
        }
    }

    /// Its sign: an open dashed circle, a half full one, or a checked one.
    @MainActor func mark(size: CGFloat, color: NSColor) -> NSImage {
        if self == .done { return Icon.checkmarkCircleFilled.image(size: size, color: color) }
        let isHalf = self == .inProgress
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let line = max(1.2, size / 10)
            let circle = rect.insetBy(dx: size * 0.09 + line / 2, dy: size * 0.09 + line / 2)
            let ring = NSBezierPath(ovalIn: circle)
            ring.lineWidth = line
            color.setStroke()
            if isHalf {
                ring.stroke()
                let half = NSBezierPath()
                let center = NSPoint(x: circle.midX, y: circle.midY)
                half.move(to: center)
                half.appendArc(withCenter: center, radius: circle.width / 2 - line * 1.4, startAngle: 90, endAngle: 270)
                half.close()
                color.setFill()
                half.fill()
            } else {
                let dash = circle.width * .pi / 8
                ring.setLineDash([dash * 0.55, dash * 0.45], count: 2, phase: 0)
                ring.stroke()
            }
            return true
        }
    }
}

/// A ticket's status under the platform's own name, with the sign and color
/// of what it means. `trailing` is for what makes a button of it.
struct TicketStatusPill<Trailing: View>: View {
    let name: String
    let progress: AgentTicket.Progress
    var markSize: CGFloat = 12
    /// Room above and below the name.
    var padding: CGFloat = 2
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let color = progress.color
        HStack(spacing: 4) {
            Image(nsImage: progress.mark(size: markSize, color: progress.nsColor))
            Text(name).foregroundStyle(Color.ink(0.92)).layoutPriority(1)
            trailing
        }
        .lineLimit(1)
        .padding(.leading, 5)
        .padding(.trailing, 7)
        .padding(.vertical, padding)
        .background(RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(color.opacity(0.55)))
        .contentShape(RoundedRectangle(cornerRadius: 5))
    }
}

extension TicketStatusPill where Trailing == EmptyView {
    init(name: String, progress: AgentTicket.Progress, markSize: CGFloat = 12) {
        self.init(name: name, progress: progress, markSize: markSize, trailing: { EmptyView() })
    }
}

extension AgentTicket.Progress {
    /// The pill as a picture, for a menu item's title. It is drawn anew for the appearance it shows in.
    @MainActor func pill(_ name: String, font: NSFont) -> NSImage {
        let color = menuColor
        let text = NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let words = text.size()
        let markSize = (font.pointSize * 0.95).rounded()
        let height = (words.height + 4).rounded(.up)
        let width = (6 + markSize + 4 + words.width + 8).rounded(.up)
        let mark = mark(size: markSize, color: color)
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            color.withAlphaComponent(0.18).setFill()
            shape.fill()
            color.withAlphaComponent(0.6).setStroke()
            shape.stroke()
            mark.draw(in: NSRect(x: 6, y: (rect.height - markSize) / 2, width: markSize, height: markSize))
            text.draw(at: NSPoint(x: 6 + markSize + 4, y: (rect.height - words.height) / 2))
            return true
        }
    }
}
