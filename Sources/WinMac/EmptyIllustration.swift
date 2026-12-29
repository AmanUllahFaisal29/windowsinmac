import SwiftUI

/// Small hand-drawn sketches for the empty clipboard lists: one smooth white pen stroke per shape.
struct EmptyIllustration: View {
    enum Kind { case zzz, bookmark }
    let kind: Kind

    var body: some View {
        Canvas { c, _ in
            let pen = StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
            switch kind {
            case .zzz:
                for (x, y, size) in [(5.0, 43.0, 11.0), (20.0, 25.0, 15.0), (39.0, 3.0, 20.0)] {
                    let place = CGAffineTransform(translationX: x, y: y).scaledBy(x: size, y: size)
                    c.stroke(Self.z.applying(place), with: .color(.white), style: pen)
                }
            case .bookmark:
                c.stroke(Self.bookmark, with: .color(.white), style: pen)
            }
        }
        .frame(width: 64, height: 62)
        .accessibilityHidden(true)
    }

    /// A handwritten z in a 1×1 box.
    private static let z = curve(from: (0.06, 0.12), [
        ((0.30, 0.02), (0.62, 0.07), (0.86, 0.05)),
        ((1.00, 0.04), (0.98, 0.15), (0.90, 0.24)),
        ((0.66, 0.50), (0.32, 0.70), (0.09, 0.89)),
        ((0.00, 0.97), (0.06, 1.02), (0.17, 0.99)),
        ((0.42, 0.91), (0.70, 0.93), (1.02, 0.95)),
    ])

    /// Slightly uneven, with the pen overshooting a touch where the outline meets itself.
    private static let bookmark = curve(from: (21, 7), [
        ((29, 5), (37, 5), (43, 5.5)),
        ((47, 6), (48.6, 8.5), (48.5, 13)),
        ((48.2, 27), (49.2, 40), (48.6, 52)),
        ((48.4, 57), (46, 58), (42.5, 55)),
        ((39.5, 52.5), (36.5, 49.5), (34, 47.3)),
        ((32.5, 46), (31.2, 46), (29.7, 47.3)),
        ((26.8, 49.8), (24, 52.5), (21, 55.2)),
        ((17.6, 58.3), (15.5, 57), (15.6, 52.5)),
        ((16, 38), (15, 26), (15.6, 13)),
        ((15.8, 8), (18.5, 6), (25, 5)),
    ])

    private typealias Point = (Double, Double)

    private static func curve(from start: Point, _ pieces: [(Point, Point, Point)]) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: start.0, y: start.1))
        for (a, b, end) in pieces {
            p.addCurve(to: CGPoint(x: end.0, y: end.1), control1: CGPoint(x: a.0, y: a.1), control2: CGPoint(x: b.0, y: b.1))
        }
        return p
    }
}
