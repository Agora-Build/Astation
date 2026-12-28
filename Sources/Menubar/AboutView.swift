import SwiftUI

/// Settings › About.
struct AboutView: View {
    let version: String
    /// As the build stamped it, "2026-12-28 09:00:30 UTC"; nil for a build without a stamp.
    let built: String?

    var body: some View {
        VStack(spacing: 0) {
            AstationMark().frame(width: 104, height: 104).shadow(color: .black.opacity(0.25), radius: 10, y: 5)
            Text("Astation").font(.system(size: 30, weight: .semibold)).padding(.top, 20)
            Text("Talk to and steer your coding agents in real time").foregroundStyle(.secondary).padding(.top, 4)
            VStack(spacing: 0) {
                row("Version", version)
                if let built {
                    Divider()
                    row("Built", Self.when(built)).help(built)
                }
            }
            .card()
            .frame(width: 400)
            .padding(.top, 28)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// The stamp in the owner's own time and format.
    static func when(_ stamp: String) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        format.timeZone = .gmt
        return format.date(from: stamp)?.formatted(date: .long, time: .shortened) ?? stamp
    }
}

/// Astation's picture: a station's mast sending to both sides.
struct AstationMark: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 100, center = CGPoint(x: 50 * unit, y: 43 * unit)
            let tile = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 23 * unit, style: .continuous)
            context.fill(tile, with: .linearGradient(Gradient(colors: [Color(WindowLook.rgb(0x5B9BFF)), Color(WindowLook.rgb(0x1E4FC4))]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            for (radius, opacity) in [(16.0, 1.0), (28.0, 0.7)] {
                for side in [0.0, 180.0] {
                    var wave = Path()
                    wave.addArc(center: center, radius: radius * unit, startAngle: .degrees(side - 42), endAngle: .degrees(side + 42), clockwise: false)
                    context.stroke(wave, with: .color(.white.opacity(opacity)), style: StrokeStyle(lineWidth: 5.5 * unit, lineCap: .round))
                }
            }
            var mast = Path()
            mast.move(to: center)
            mast.addLine(to: CGPoint(x: center.x, y: 78 * unit))
            context.stroke(mast, with: .color(.white), style: StrokeStyle(lineWidth: 5.5 * unit, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: center.x - 7 * unit, y: center.y - 7 * unit, width: 14 * unit, height: 14 * unit)), with: .color(.white))
        }
        .accessibilityHidden(true)
    }
}
