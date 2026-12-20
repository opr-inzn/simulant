import SwiftUI

extension EnvironmentValues {
    // The panel is kept when hidden, so animations stop while it is not on screen.
    @Entry var panelIsShown = true
}

enum IconMotion {
    case none, spark, pulse
}

struct TaskIcon: View {
    let seed: String
    let color: Color
    var motion: IconMotion = .none
    var dot: Color? = nil
    @Environment(\.panelIsShown) private var panelIsShown

    private static let size: CGFloat = 22
    private static let margin: CGFloat = 5

    var body: some View {
        Group {
            if motion == .none {
                canvas(time: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !panelIsShown)) { context in
                    canvas(time: context.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .frame(width: Self.size + 2 * Self.margin, height: Self.size + 2 * Self.margin)
        .padding(-Self.margin)
    }

    private func canvas(time: Double?) -> some View {
        Canvas { context, size in
            let shape = IconShape(seed: seed, center: CGPoint(x: size.width / 2, y: size.height / 2), radius: Self.size / 2)
            var iconContext = context
            if motion == .pulse, let time {
                iconContext.opacity = 0.55 + 0.45 * (0.5 + 0.5 * cos(time * 2 * .pi / 2.4))
            }
            shape.draw(in: iconContext, color: color)
            if motion == .spark, let time {
                drawSpark(in: context, shape: shape, time: time)
            }
            // A small dot in the top right corner, clear of the arms, that stays solid while the icon pulses.
            if let dot {
                let point = CGPoint(x: size.width / 2 + Self.size / 2 - 1.5, y: size.height / 2 - Self.size / 2 + 1.5)
                context.fill(Path(ellipseIn: CGRect(x: point.x - 2.6, y: point.y - 2.6, width: 5.2, height: 5.2)), with: .color(dot))
            }
        }
    }

    private func drawSpark(in context: GraphicsContext, shape: IconShape, time: Double) {
        let period = 1.6
        var phase = SeededRandom(seed: seed)
        let offset = Double(phase.next(1000)) / 1000 * period
        let cycle = Int(((time + offset) / period).rounded(.down))
        let progress = (time + offset) / period - Double(cycle)
        var random = SeededRandom(seed: seed + String(cycle))
        let spoke = shape.spokes[random.next(shape.spokes.count)]
        let outward = random.next(3) != 0
        let eased = progress * progress * (3 - 2 * progress)
        let from = outward ? spoke.start : spoke.end
        let to = outward ? spoke.end : spoke.start
        let point = CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)
        let strength = sin(.pi * progress)

        var trail = Path()
        trail.move(to: from)
        trail.addLine(to: point)
        context.stroke(trail, with: .color(.white.opacity(0.45 * strength)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

        if progress > 0.75 {
            let arrive = (progress - 0.75) / 0.25
            let dot = CGRect(x: to.x - 2.4, y: to.y - 2.4, width: 4.8, height: 4.8)
            context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.8 * sin(.pi * arrive))))
        }

        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 2.5))
            let glow = CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7)
            layer.fill(Path(ellipseIn: glow), with: .color(color.opacity(strength)))
        }
        let core = CGRect(x: point.x - 1.2, y: point.y - 1.2, width: 2.4, height: 2.4)
        context.fill(Path(ellipseIn: core), with: .color(.white.opacity(strength)))
    }
}

private struct IconShape {
    struct Spoke {
        let start: CGPoint
        let end: CGPoint
        let branches: [(CGPoint, CGPoint)]
    }

    let spokes: [Spoke]
    let squareEnds: Bool
    let center: CGPoint

    init(seed: String, center: CGPoint, radius: CGFloat) {
        var random = SeededRandom(seed: seed)
        let count = [3, 4, 4, 6][random.next(4)]
        let turn = Double(random.next(4)) * .pi / 4 + .pi / 4
        let inner = radius * (0.25 + Double(random.next(3)) * 0.08)
        squareEnds = random.next(2) == 0
        let hasBranches = random.next(3) == 0
        self.center = center

        func point(_ origin: CGPoint, _ distance: Double, _ angle: Double) -> CGPoint {
            CGPoint(x: origin.x + distance * cos(angle), y: origin.y + distance * sin(angle))
        }

        spokes = (0..<count).map { index in
            let angle = turn + 2 * .pi * Double(index) / Double(count)
            var branches: [(CGPoint, CGPoint)] = []
            if hasBranches {
                let middle = point(center, radius * 0.55, angle)
                branches = [-0.6, 0.6].map { (middle, point(middle, radius * 0.3, angle + $0)) }
            }
            return Spoke(start: point(center, inner, angle), end: point(center, radius * 0.78, angle), branches: branches)
        }
    }

    func draw(in context: GraphicsContext, color: Color) {
        let style = StrokeStyle(lineWidth: 1.2, lineCap: .round)
        for spoke in spokes {
            var line = Path()
            line.move(to: spoke.start)
            line.addLine(to: spoke.end)
            for (from, to) in spoke.branches {
                line.move(to: from)
                line.addLine(to: to)
            }
            context.stroke(line, with: .color(color), style: style)
            let dot = CGRect(x: spoke.end.x - 1.9, y: spoke.end.y - 1.9, width: 3.8, height: 3.8)
            context.stroke(squareEnds ? Path(dot) : Path(ellipseIn: dot), with: .color(color), lineWidth: 1.2)
        }
        let core = CGRect(x: center.x - 2.3, y: center.y - 2.3, width: 4.6, height: 4.6)
        context.stroke(squareEnds ? Path(ellipseIn: core) : Path(core), with: .color(color), lineWidth: 1.3)
    }
}

struct SeededRandom {
    private var state: UInt64

    init(seed: String) {
        state = seed.utf8.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }

    mutating func next(_ bound: Int) -> Int {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return Int(value % UInt64(bound))
    }
}
