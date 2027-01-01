import SwiftUI

/// At the end of a chat, as long as its agent works.
struct AgentWorkingLine: View {
    var body: some View {
        HStack(spacing: 9) {
            WorkingFace().frame(width: 24, height: 24).foregroundStyle(.blue)
            Text("Working…").foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The agent's terminal with a face: it looks at the reader, types, hammers, and smiles. The twin of the phones'
/// `WorkingFacePainter`, on a square of 32.
struct WorkingFace: View {
    /// How long each of them shows, in seconds.
    static let look = 1.5, type = 2.0, tool = 2.0, smile = 1.5
    static let all = look + type + tool + smile
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        // With less motion it only looks at the reader.
        if isStill { Self.face(at: 0.7) } else {
            TimelineView(.animation(minimumInterval: 1 / 30)) { Self.face(at: $0.date.timeIntervalSinceReferenceDate) }
        }
    }

    static func face(at time: TimeInterval) -> some View {
        SwiftUI.Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            var pen = Pen(context: context)
            pen.face(time.truncatingRemainder(dividingBy: all))
        }
        .accessibilityHidden(true)
    }

    private struct Pen {
        var context: GraphicsContext

        private func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        private func line(_ path: Path, _ width: CGFloat) {
            context.stroke(path, with: .foreground, style: .init(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
        private func lines(_ width: CGFloat, _ points: [CGPoint]) { line(Path { $0.addLines(points) }, width) }
        private func across(_ from: CGFloat, _ to: CGFloat, _ y: CGFloat) { lines(2.2, [CGPoint(x: from, y: y), CGPoint(x: to, y: y)]) }
        private func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) {
            context.fill(Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius), with: .foreground)
        }

        mutating func face(_ time: Double) {
            line(Path(roundedRect: CGRect(x: 3.2, y: 4.2, width: 25.6, height: 21), cornerRadius: 4.4), 2.4)
            bar(11, 28, 10, 2, 1)
            var at = time
            if at < look { return eyes(at) }
            at -= look
            if at < type { return typing(at) }
            at -= type
            if at < tool { return hammer(at.truncatingRemainder(dividingBy: tool / 3)) }
            smiling(at - tool)
        }

        /// From the side to the reader, and a blink.
        private func eyes(_ at: Double) {
            let aside: CGFloat = -2.6 * (1 - ease(min(1, max(0, (at - 0.25) / 0.25)))), open: CGFloat = min(1, max(0.12, abs(at - 1) / 0.09))
            for eye: CGFloat in [11.6, 20.4] { bar(eye + aside - 1.55, 12.6 - 2.7 * open, 3.1, 5.4 * open, min(1.55, 2.7 * open)) }
            across(14 + aside * 0.6, 18 + aside * 0.6, 19.4)
        }

        /// Letter by letter, seven in each of two lines.
        private func typing(_ at: Double) {
            let letters = min(14, Int(at / 0.115)), one = CGFloat(min(letters, 7)), two = CGFloat(letters) - one
            lines(2.3, [CGPoint(x: 8, y: 9), CGPoint(x: 10.9, y: 11.8), CGPoint(x: 8, y: 14.6)])
            if one > 0 { across(14.4, 14.4 + one * 1.4, 11.8) }
            if two > 0 { across(8.2, 8.2 + two * 1.5, 19.4) }
            if letters == 14, at.truncatingRemainder(dividingBy: 0.36) >= 0.2 { return }
            if one < 7 { bar(one == 0 ? 13.4 : 16 + one * 1.4, 9.8, 2.2, 4, 0.6) } else { bar(two == 0 ? 7.2 : 10.4 + two * 1.5, 17.4, 2.2, 4, 0.6) }
        }

        /// It lifts, strikes at 0.52, and sparks fly.
        private mutating func hammer(_ at: Double) {
            let up = at < 0.4 ? ease(at / 0.4) : at < 0.52 ? 1 - pow((at - 0.4) / 0.12, 2) : 0
            bar(15.5, 20.2, 10.5, 2.5, 1.2)
            if at >= 0.52 {
                let far: CGFloat = (at - 0.52) / 0.147 * 1.6
                lines(1.5, [CGPoint(x: 25 + far, y: 16.6 - far), CGPoint(x: 25.4 + far, y: 16.2 - far)])
                lines(1.5, [CGPoint(x: 22.6, y: 14.6 - far), CGPoint(x: 22.6, y: 14 - far)])
            }
            context.translateBy(x: 8.6, y: 20.6)
            context.rotate(by: .degrees(62 - 58 * up))
            bar(-1.25, -11.4, 2.5, 12.4, 1.25)
            bar(-3.6, -13.2, 8, 4.6, 1.4)
        }

        /// And nods twice.
        private mutating func smiling(_ at: Double) {
            context.translateBy(x: 0, y: 0.4 - 0.9 * abs(sin(at / smile * 2 * .pi)))
            for x: CGFloat in [9.5, 18.3] {
                line(Path {
                    $0.move(to: CGPoint(x: x, y: 13.4))
                    $0.addQuadCurve(to: CGPoint(x: x + 4.2, y: 13.4), control: CGPoint(x: x + 2.1, y: 8.6))
                }, 2.3)
            }
            let mouth = Path {
                $0.move(to: CGPoint(x: 11, y: 16.8))
                $0.addCurve(to: CGPoint(x: 21, y: 16.8), control1: CGPoint(x: 13, y: 21.4), control2: CGPoint(x: 19, y: 21.4))
                $0.closeSubpath()
            }
            context.fill(mouth, with: .foreground)
            line(mouth, 2.3)
        }
    }
}
