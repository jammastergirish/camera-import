import SwiftUI
import AppKit
import GraphiteEmber

// Camera Import's own pieces. The shared theme and components come from the
// GraphiteEmber package.

// MARK: - Drawn artwork (app icon)

enum AppArtwork {
    /// Near-black squircle with an ember arrow dropping into a tray.
    static func appIcon() -> NSImage { SquircleIcon.image(mark: drawMark) }

    /// Handles the build script's `--write-iconset <folder>` launch flag.
    static func writeIconsetIfRequested() { SquircleIcon.writeIconsetIfRequested(mark: drawMark) }

    private static func drawMark(in r: NSRect) {
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + r.width * x, y: r.minY + r.height * y) }
        let path = NSBezierPath()
        path.lineWidth = r.width * 0.06
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: p(0.5, 0.77)); path.line(to: p(0.5, 0.41))
        path.move(to: p(0.36, 0.54)); path.line(to: p(0.5, 0.40)); path.line(to: p(0.64, 0.54))
        path.move(to: p(0.25, 0.42)); path.line(to: p(0.25, 0.25)); path.line(to: p(0.75, 0.25)); path.line(to: p(0.75, 0.42))
        NSColor(Theme.ember).setStroke()
        path.stroke()
    }
}

// MARK: - Import button

/// Big round ember button: an arrow when idle (circling when it checks for new
/// photos), a rounded square while importing, a spinner while waiting.
struct ImportButton: View {
    var importing: Bool
    var waiting: Bool
    var enabled: Bool
    var checks: Bool
    var title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Theme.ember.opacity(importing ? 0.9 : 0.5), lineWidth: 2).frame(width: 46, height: 46)
                if waiting {
                    EmberSpinner(size: 18)
                } else if importing {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.ember).frame(width: 16, height: 16)
                } else {
                    Circle().fill(Theme.ember).frame(width: 34, height: 34)
                    Image(systemName: checks ? "arrow.clockwise" : "arrow.down").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                }
            }
            .frame(width: 50, height: 50)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || waiting)
        .opacity(enabled ? 1 : 0.35)
        .help(importing ? "Stop importing" : title)
        .accessibilityLabel(importing ? "Stop importing" : title)
    }
}

// MARK: - Progress bar

struct EmberBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.10))
                Capsule().fill(Theme.ember).frame(width: max(4, g.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}
