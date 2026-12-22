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
        let shape = IconShape.cached(seed: seed, size: Self.size + 2 * Self.margin, radius: Self.size / 2)
        // The icon is drawn once, and the light moves on top of it.
        ZStack {
            Canvas { context, _ in shape.draw(in: context, color: color) }
            if motion != .none, panelIsShown {
                LightView(shape: shape, color: color, leg: motion == .spark ? 2.4 : 4.8)
            }
        }
        .frame(width: Self.size + 2 * Self.margin, height: Self.size + 2 * Self.margin)
        .padding(-Self.margin)
    }
}

// One light tours the icon: from an end ring in along its arm, around the hub to the next arm, out to that ring, where it rests a moment, and on. A waiting agent's light takes the same route at half speed.
// Core Animation plays it by itself. Drawn by SwiftUI, every frame laid out the whole panel again, which took a third of a processor core.
private struct LightView: NSViewRepresentable {
    let shape: IconShape
    let color: Color
    // The seconds the light takes from one ring to the next.
    let leg: Double

    func makeNSView(context: Context) -> LightNSView { LightNSView() }

    func updateNSView(_ view: LightNSView, context: Context) {
        view.show(shape, color: NSColor(color).cgColor, leg: leg)
    }
}

private final class LightNSView: NSView {
    private var shown: (seed: String, color: CGColor, leg: Double)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
    }

    // Counts from the top left like the icon's canvas. AppKit sets the layer's isGeometryFlipped from this, and undoes it when it is only set on the layer.
    override var isFlipped: Bool { true }

    required init?(coder: NSCoder) { nil }

    private static let glowRadius = 9.0
    private static var glows: [CGColor: CGImage] = [:]

    // The glow of a circle 7 points wide, blurred by 2.5 points. It is drawn once for each color, so moving it only moves a picture.
    private static func glow(_ color: CGColor) -> CGImage? {
        if let known = glows[color] { return known }
        let scale = 2.0, side = Int(2 * glowRadius * scale), middle = glowRadius * scale
        let stops = (0...8).map { Double($0) / 8 }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: stops.map { color.copy(alpha: $0 == 1 ? 0 : 0.66 * exp(-pow($0 * glowRadius, 2) / 18))! } as CFArray, locations: stops.map { CGFloat($0) }) else { return nil }
        let center = CGPoint(x: middle, y: middle)
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: middle, options: [])
        let image = context.makeImage()
        glows[color] = image
        return image
    }

    // Clicks are for the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // The panel updates every second, and the light only starts again when its icon, color or speed changed.
    func show(_ shape: IconShape, color: CGColor, leg: Double) {
        if let shown, shown.seed == shape.seed, shown.color == color, shown.leg == leg { return }
        shown = (shape.seed, color, leg)
        guard let layer, !shape.spokes.isEmpty else { return }
        layer.sublayers = nil

        let steps = 72
        let count = shape.spokes.count
        let duration = leg * Double(count)
        // Where the light is at each step of the whole tour, as the leg it is on and how far along it.
        let places: [(leg: Int, distance: Double)] = (0...steps * count).map { step in
            let index = min(step / steps, count - 1)
            // The first fifth of each leg rests on the ring, the rest moves, slow at both ends.
            let rest = 0.2
            let moving = max(0, (Double(step - index * steps) / Double(steps) - rest) / (1 - rest))
            return (index, moving * moving * (3 - 2 * moving) * shape.routes[index].length)
        }
        // The clock sets where the tour is, so a light that starts again goes on where it would be.
        let start = (Date().timeIntervalSinceReferenceDate + shape.phaseFraction * duration).truncatingRemainder(dividingBy: duration)
        func animate(_ target: CALayer, _ key: String, _ values: [Any]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.duration = duration
            animation.timeOffset = start
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            target.add(animation, forKey: key)
        }
        func dot(_ diameter: CGFloat, _ color: CGColor) -> CALayer {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            dot.cornerRadius = diameter / 2
            dot.backgroundColor = color
            return dot
        }
        func follow(_ target: CALayer, behind: Double) {
            animate(target, "position", places.map { NSValue(point: shape.routes[$0.leg].point(at: max(0, $0.distance - behind))) })
            layer.addSublayer(target)
        }

        // The trail is 4 points long and fades out: dots half a point apart, each covered by about two others.
        for step in 0..<8 {
            let behind = 4 - Double(step) / 2
            let opacity = 0.45 * (1 - behind / 4)
            guard opacity > 0 else { continue }
            follow(dot(1.3, CGColor(gray: 1, alpha: 1 - pow(1 - opacity, 1 / 2.6))), behind: behind)
        }

        // The rings the light leaves and reaches fill as it sits in them.
        for (index, spoke) in shape.spokes.enumerated() {
            let ring = dot(5, color)
            if shape.squareEnds { ring.cornerRadius = 0 }
            ring.position = spoke.end
            ring.opacity = 0
            animate(ring, "opacity", places.map { place in
                guard index == place.leg || index == (place.leg + 1) % count else { return 0.0 }
                let light = shape.routes[place.leg].point(at: place.distance)
                return 0.8 * max(0, 1 - hypot(light.x - spoke.end.x, light.y - spoke.end.y) / 3.5)
            })
            layer.addSublayer(ring)
        }

        let glow = CALayer()
        glow.bounds = CGRect(x: 0, y: 0, width: 2 * Self.glowRadius, height: 2 * Self.glowRadius)
        glow.contents = Self.glow(color)
        follow(glow, behind: 0)
        follow(dot(2.4, CGColor(gray: 1, alpha: 1)), behind: 0)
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

    let seed: String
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
        self.seed = seed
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
