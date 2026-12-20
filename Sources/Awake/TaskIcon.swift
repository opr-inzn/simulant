import SwiftUI

struct TaskIcon: View {
    let seed: String

    private static let palette: [Color] = [
        Color(red: 0.36, green: 0.80, blue: 0.85),
        Color(red: 0.45, green: 0.82, blue: 0.50),
        Color(red: 0.62, green: 0.48, blue: 0.95),
        Color(red: 0.98, green: 0.62, blue: 0.25),
        Color(red: 0.90, green: 0.38, blue: 0.85),
        Color(red: 0.38, green: 0.58, blue: 0.98),
    ]

    var body: some View {
        Canvas { context, size in
            var random = SeededRandom(seed: seed)
            let color = Self.palette[random.next(Self.palette.count)]
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            let spokes = [3, 4, 4, 6][random.next(4)]
            let turn = Double(random.next(4)) * .pi / 4 + .pi / 4
            let inner = radius * (0.25 + Double(random.next(3)) * 0.08)
            let squareEnds = random.next(2) == 0
            let branches = random.next(3) == 0
            let style = StrokeStyle(lineWidth: 1.3, lineCap: .round)

            for index in 0..<spokes {
                let angle = turn + 2 * .pi * Double(index) / Double(spokes)
                let start = point(center, inner, angle)
                let end = point(center, radius * 0.78, angle)
                var line = Path()
                line.move(to: start)
                line.addLine(to: end)
                if branches {
                    let middle = point(center, radius * 0.55, angle)
                    for side in [-0.6, 0.6] {
                        line.move(to: middle)
                        line.addLine(to: point(middle, radius * 0.3, angle + side))
                    }
                }
                context.stroke(line, with: .color(color), style: style)
                let dot = CGRect(x: end.x - 2.2, y: end.y - 2.2, width: 4.4, height: 4.4)
                context.stroke(squareEnds ? Path(dot) : Path(ellipseIn: dot), with: .color(color), lineWidth: 1.2)
            }
            let core = CGRect(x: center.x - 2.6, y: center.y - 2.6, width: 5.2, height: 5.2)
            context.stroke(squareEnds ? Path(ellipseIn: core) : Path(core), with: .color(color), lineWidth: 1.3)
        }
        .frame(width: 26, height: 26)
    }

    private func point(_ center: CGPoint, _ distance: Double, _ angle: Double) -> CGPoint {
        CGPoint(x: center.x + distance * cos(angle), y: center.y + distance * sin(angle))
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
