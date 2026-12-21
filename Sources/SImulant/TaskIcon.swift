import SwiftUI

extension EnvironmentValues {
    // The panel is kept when hidden, so animations stop while it is not on screen.
    @Entry var panelIsShown = true
}

enum IconMotion {
    case none, spark, wait
}

struct TaskIcon: View {
    let seed: String
    let color: Color
    var motion: IconMotion = .none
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
        let shape = IconShape.cached(seed: seed, size: Self.size + 2 * Self.margin, radius: Self.size / 2)
        return Canvas { context, _ in
            shape.draw(in: context, color: color)
            if let time {
                switch motion {
                case .spark: drawLight(in: context, shape: shape, time: time, leg: 2.4)
                case .wait: drawLight(in: context, shape: shape, time: time, leg: 4.8)
                case .none: break
                }
            }
        }
    }

    // One light tours the icon: from an end ring in along its arm, around the hub to the next arm, out to that ring, where it rests a moment, and on. A waiting agent's light takes the same route at half speed.
    private func drawLight(in context: GraphicsContext, shape: IconShape, time: Double, leg: Double) {
        let count = shape.spokes.count
        guard count > 0 else { return }
        let offset = shape.phaseFraction * leg * Double(count)
        let position = (time + offset) / leg
        let legIndex = Int(position.rounded(.down))
        let from = (legIndex % count + count) % count
        let to = (from + 1) % count
        let route = shape.routes[from]

        // The first fifth of each leg rests on the ring, the rest moves, slow at both ends.
        let rest = 0.2
        let local = position - Double(legIndex)
        let moving = max(0, (local - rest) / (1 - rest))
        let eased = moving * moving * (3 - 2 * moving)
        let distance = eased * route.length
        let light = route.point(at: distance)

        var trail = Path()
        trail.move(to: route.point(at: max(0, distance - 4)))
        for step in 1...8 {
            trail.addLine(to: route.point(at: max(0, distance - 4 + 4 * Double(step) / 8)))
        }
        context.stroke(trail, with: .linearGradient(Gradient(colors: [.white.opacity(0), .white.opacity(0.45)]), startPoint: route.point(at: max(0, distance - 4)), endPoint: light), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))

        // The rings the light leaves and reaches fill as it sits in them.
        for index in [from, to] {
            let end = shape.spokes[index].end
            let near = max(0, 1 - hypot(light.x - end.x, light.y - end.y) / 3.5)
            guard near > 0 else { continue }
            let ring = CGRect(x: end.x - 2.5, y: end.y - 2.5, width: 5, height: 5)
            context.fill(shape.squareEnds ? Path(ring) : Path(ellipseIn: ring), with: .color(color.opacity(0.8 * near)))
        }

        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 2.5))
            let glow = CGRect(x: light.x - 3.5, y: light.y - 3.5, width: 7, height: 7)
            layer.fill(Path(ellipseIn: glow), with: .color(color))
        }
        let core = CGRect(x: light.x - 1.2, y: light.y - 1.2, width: 2.4, height: 2.4)
        context.fill(Path(ellipseIn: core), with: .color(.white))
    }
}

private struct IconShape {
    struct Spoke {
        let angle: Double
        // Where the arm meets the hub.
        let start: CGPoint
        // Where the arm meets its end ring. The arm stops there instead of running on to the ring's center.
        let armEnd: CGPoint
        let end: CGPoint
        let branches: [(CGPoint, CGPoint)]
    }

    // A line through points, measured so a light can move along it at an even speed.
    struct Route {
        let points: [CGPoint]
        let lengths: [Double]
        var length: Double { lengths.last ?? 0 }

        init(_ points: [CGPoint]) {
            self.points = points
            var total = 0.0
            var lengths = [0.0]
            for (a, b) in zip(points, points.dropFirst()) {
                total += hypot(b.x - a.x, b.y - a.y)
                lengths.append(total)
            }
            self.lengths = lengths
        }

        func point(at distance: Double) -> CGPoint {
            guard let first = points.first else { return .zero }
            for index in 1..<max(1, points.count) where lengths[index] >= distance {
                let span = lengths[index] - lengths[index - 1]
                let t = span > 0 ? (distance - lengths[index - 1]) / span : 0
                let a = points[index - 1], b = points[index]
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            return points.last ?? first
        }
    }

    static let ringHalf: CGFloat = 1.9
    static let hubHalf: CGFloat = 2.3

    let spokes: [Spoke]
    let routes: [Route]
    let phaseFraction: Double
    let squareEnds: Bool
    let center: CGPoint

    @MainActor private static var cache: [String: IconShape] = [:]

    @MainActor static func cached(seed: String, size: CGFloat, radius: CGFloat) -> IconShape {
        if let existing = cache[seed] { return existing }
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        let shape = IconShape(seed: seed, center: CGPoint(x: size / 2, y: size / 2), radius: radius)
        cache[seed] = shape
        return shape
    }

    init(seed: String, center: CGPoint, radius: CGFloat) {
        var random = SeededRandom(seed: seed)
        let count = [3, 4, 4, 6][random.next(4)]
        let turn = Double(random.next(4)) * .pi / 4 + .pi / 4
        // Once picked the gap between the hub and the arms. The arms now reach the hub, but the draw stays so every project keeps the rest of its icon.
        _ = random.next(3)
        let squareEnds = random.next(2) == 0
        let hasBranches = random.next(3) == 0
        self.squareEnds = squareEnds
        self.center = center

        var phaseRandom = SeededRandom(seed: seed)
        self.phaseFraction = Double(phaseRandom.next(1000)) / 1000

        func point(_ origin: CGPoint, _ distance: Double, _ angle: Double) -> CGPoint {
            CGPoint(x: origin.x + distance * cos(angle), y: origin.y + distance * sin(angle))
        }

        let builtSpokes = (0..<count).map { index in
            let angle = turn + 2 * .pi * Double(index) / Double(count)
            var branches: [(CGPoint, CGPoint)] = []
            if hasBranches {
                let middle = point(center, radius * 0.55, angle)
                branches = [-0.6, 0.6].map { (middle, point(middle, radius * 0.3, angle + $0)) }
            }
            let end = point(center, radius * 0.78, angle)
            return Spoke(angle: angle, start: Self.edge(of: center, half: Self.hubHalf, square: !squareEnds, toward: angle), armEnd: Self.edge(of: end, half: Self.ringHalf, square: squareEnds, toward: angle + .pi), end: end, branches: branches)
        }
        self.spokes = builtSpokes
        self.routes = (0..<count).map { from in
            Self.makeRoute(spokes: builtSpokes, center: center, squareEnds: squareEnds, from: from, to: (from + 1) % count)
        }
    }

    // Where a line from `origin` at `angle` leaves a circle of radius `half`, or an upright square that far from its center to each side.
    static func edge(of origin: CGPoint, half: CGFloat, square: Bool, toward angle: Double) -> CGPoint {
        let distance = square ? half / max(abs(cos(angle)), abs(sin(angle))) : half
        return CGPoint(x: origin.x + distance * cos(angle), y: origin.y + distance * sin(angle))
    }

    // From the middle of one end ring, in along its arm, around the hub's outline to the next arm, and out to the middle of that arm's ring.
    private static func makeRoute(spokes: [Spoke], center: CGPoint, squareEnds: Bool, from: Int, to: Int) -> Route {
        let a = spokes[from], b = spokes[to]
        let hubIsSquare = !squareEnds
        var sweep = b.angle - a.angle
        if sweep <= 0 { sweep += 2 * .pi }
        var points = [a.end, a.armEnd]
        let steps = 12
        for step in 0...steps {
            points.append(Self.edge(of: center, half: Self.hubHalf, square: hubIsSquare, toward: a.angle + sweep * Double(step) / Double(steps)))
        }
        points += [b.armEnd, b.end]
        return Route(points)
    }

    static let ringLine: CGFloat = 1.2
    static let hubLine: CGFloat = 1.3

    func draw(in context: GraphicsContext, color: Color) {
        let style = StrokeStyle(lineWidth: 1.2, lineCap: .round)
        func box(_ middle: CGPoint, _ half: CGFloat) -> CGRect {
            CGRect(x: middle.x - half, y: middle.y - half, width: 2 * half, height: 2 * half)
        }
        func outline(_ rect: CGRect, square: Bool) -> Path {
            square ? Path(rect) : Path(ellipseIn: rect)
        }
        context.drawLayer { layer in
            for spoke in spokes {
                var line = Path()
                line.move(to: spoke.start)
                line.addLine(to: spoke.armEnd)
                for (from, to) in spoke.branches {
                    line.move(to: from)
                    line.addLine(to: to)
                }
                layer.stroke(line, with: .color(color), style: style)
                layer.stroke(outline(box(spoke.end, Self.ringHalf), square: squareEnds), with: .color(color), lineWidth: Self.ringLine)
            }
            layer.stroke(outline(box(center, Self.hubHalf), square: !squareEnds), with: .color(color), lineWidth: Self.hubLine)

            // The holes are cut out last, so an arm's rounded end or a branch that meets a ring at a slant never eats into them and each stays a clean square or circle.
            layer.blendMode = .destinationOut
            for spoke in spokes {
                layer.fill(outline(box(spoke.end, Self.ringHalf - Self.ringLine / 2), square: squareEnds), with: .color(.black))
            }
            layer.fill(outline(box(center, Self.hubHalf - Self.hubLine / 2), square: !squareEnds), with: .color(.black))
        }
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
