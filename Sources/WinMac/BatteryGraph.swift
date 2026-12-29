import AppKit

struct BatteryPoint {
    let date: Date
    let health: Double
    let cycles: Int
}

/// Daily health graph at the top of the dropdown; hover to read a day.
final class BatteryGraphView: NSView {
    private let points: [BatteryPoint]
    private var hovered: Int?

    init(points: [BatteryPoint]) {
        self.points = points
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 190))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Battery health by day")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private var plot: NSRect { NSRect(x: 46, y: 42, width: bounds.width - 66, height: bounds.height - 76) }
    /// A multiple of 5 with room under the lowest reading; the top is always 100%, the as-new capacity.
    private var floorValue: Double { max(0, min(90, (((points.map(\.health).min() ?? 90) - 1) / 5).rounded(.down) * 5)) }

    private func spot(_ point: BatteryPoint) -> NSPoint {
        let span = points.last!.date.timeIntervalSince(points[0].date)
        let x = span > 0 ? point.date.timeIntervalSince(points[0].date) / span : 0.5
        return NSPoint(x: plot.minX + plot.width * x,
                       y: plot.minY + plot.height * (point.health - floorValue) / (100 - floorValue))
    }

    override func mouseMoved(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        hovered = points.indices.min { abs(spot(points[$0]).x - x) < abs(spot(points[$1]).x - x) }
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        hovered = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let last = points.last else { return }
        let small = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        func text(_ string: String, at x: CGFloat, _ y: CGFloat, align: CGFloat, font: NSFont, color: NSColor) {
            let label = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
            label.draw(at: NSPoint(x: x - label.size().width * align, y: y))
        }
        func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
        func day(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }

        // Header: the hovered day, or the latest reading.
        let shown = hovered.map { points[$0] } ?? last
        text("Battery health", at: 16, bounds.maxY - 22, align: 0, font: .systemFont(ofSize: 12, weight: .semibold), color: .labelColor)
        text("\(day(shown.date)): \(percent(shown.health)), \(shown.cycles) cycles", at: plot.maxX, bounds.maxY - 21,
             align: 1, font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), color: .secondaryLabelColor)

        let step: Double = 100 - floorValue > 25 ? 10 : 5
        for value in stride(from: 100, through: floorValue, by: -step) {
            let y = plot.minY + plot.height * (value - floorValue) / (100 - floorValue)
            NSColor.separatorColor.setFill()
            NSRect(x: plot.minX, y: y, width: plot.width, height: 1).fill()
            text(percent(value), at: plot.minX - 8, y - 6, align: 1, font: small, color: .secondaryLabelColor)
        }
        // A day number under every reading, newest first so the latest always shows; crowded ones are skipped.
        // The month goes below the first label of each month.
        var labelled: [Int] = []
        var limit = CGFloat.infinity
        for index in points.indices.reversed() {
            let x = spot(points[index]).x
            let width = NSAttributedString(string: "\(Calendar.current.component(.day, from: points[index].date))",
                                           attributes: [.font: small]).size().width
            guard x + width / 2 <= limit else { continue }
            labelled.append(index)
            limit = x - width / 2 - 3
        }
        var month = "", monthEnd = -CGFloat.infinity
        for index in labelled.reversed() {
            let date = points[index].date, x = spot(points[index]).x
            text("\(Calendar.current.component(.day, from: date))", at: x, 22, align: 0.5, font: small,
                 color: index == hovered ? .labelColor : .secondaryLabelColor)
            let name = date.formatted(.dateTime.month(.abbreviated))
            if name != month, x - 10 > monthEnd {
                text(name, at: x, 8, align: 0.5, font: small, color: .secondaryLabelColor)
                month = name
                monthEnd = x + 14
            }
        }

        if let hovered {
            NSColor.tertiaryLabelColor.setFill()
            NSRect(x: spot(points[hovered]).x - 0.5, y: plot.minY, width: 1, height: plot.height).fill()
        }
        let line = NSBezierPath()
        line.lineWidth = 2
        line.lineJoinStyle = .round
        line.move(to: spot(points[0]))
        points.dropFirst().forEach { line.line(to: spot($0)) }
        NSColor.controlAccentColor.setStroke()
        line.stroke()
        // Dots mark days with a reading, while there is room for them; the line bridges missing days.
        NSColor.controlAccentColor.setFill()
        for (index, point) in points.enumerated() {
            let emphasized = index == (hovered ?? points.count - 1)
            guard emphasized || points.count <= 31 else { continue }
            let radius: CGFloat = emphasized ? 4 : 2.5, center = spot(point)
            NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
        }
    }
}
