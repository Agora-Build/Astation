import SwiftUI

/// The canvas as it is now, and a line about it. A press opens it.
struct CanvasCard: View {
    let canvas: OpenCanvas
    let words: String
    let isDrawing: Bool

    var body: some View {
        Button(action: canvas.open) {
            CanvasFrame(canvas: canvas, words: words, isDrawing: isDrawing) { Text("Open").fontWeight(.medium).foregroundStyle(Color.accentColor) }
                .contentShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 372)
        .textSelection(.disabled)
    }
}

/// Its picture over a line, which ends with something to press.
struct CanvasFrame<End: View>: View {
    let canvas: OpenCanvas
    let words: String
    var isDrawing = false
    @ViewBuilder let end: End

    var body: some View {
        VStack(spacing: 0) {
            CanvasPicture(canvas)
            Color(WindowLook.line).frame(height: 1)
            HStack(spacing: 7) {
                Group { if isDrawing { BeatingDot() } else { Image(systemName: "scribble").foregroundStyle(Color.secondary) } }
                    .frame(width: 15).accessibilityHidden(true)
                Text(words).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                end
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 11).padding(.vertical, 7)
        }
        .background(Color(WindowLook.page))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color(WindowLook.line)))
    }
}

/// The part of the paper with something on it. The paper is white in both looks.
struct CanvasPicture: View {
    @ObservedObject private var canvas: OpenCanvas

    init(_ canvas: OpenCanvas) { self.canvas = canvas }

    var body: some View {
        Drawn(all: canvas.canvas.things, visible: canvas.visible).equatable()
            .aspectRatio(5 / 3, contentMode: .fit)
            .accessibilityHidden(true)
    }

    /// Drawn again only with other things: much else of the canvas changes, and hundreds of lines take their time.
    private struct Drawn: View, Equatable {
        let all: [CanvasThing], visible: [CanvasThing]

        var body: some View {
            Canvas { context, size in
                let sheet = CanvasSheet(things: all, height: 0)
                context.withCGContext { sheet.paint(visible, sheet.part, in: $0, width: size.width) }
            }
            .background(.white).clipped()
        }
    }
}

/// Somebody is drawing. As with the discussion's sound wave, Core Animation moves it.
struct BeatingDot: NSViewRepresentable {
    static let size = CGSize(width: 7, height: 7)
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func makeNSView(context: Context) -> Dot { Dot() }
    func updateNSView(_ dot: Dot, context: Context) { dot.moves = !reducesMotion }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Dot, context: Context) -> CGSize? { Self.size }

    final class Dot: NSView {
        var moves = false { didSet { if moves != oldValue { beat() } } }

        init() {
            super.init(frame: CGRect(origin: .zero, size: BeatingDot.size))
            wantsLayer = true
            layer?.backgroundColor = CanvasThing.Ink.purple.color.cgColor
            layer?.cornerRadius = 3.5
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        /// A layer loses its animations when it leaves the window.
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); beat() }

        private func beat() {
            layer?.removeAllAnimations()
            guard moves else { return }
            let beat = CABasicAnimation(keyPath: "opacity")
            (beat.fromValue, beat.toValue, beat.duration) = (1, 0.3, 0.8)
            (beat.autoreverses, beat.repeatCount) = (true, .infinity)
            beat.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(beat, forKey: "beat")
        }
    }
}

/// What an agent's message has in place of its blocks.
struct CanvasMarks: View {
    @ObservedObject var canvas: OpenCanvas
    let message: String
    let blocks: [CanvasBlocks.Block]
    let agent: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(canvas.marks(message, blocks, agent: agent).enumerated()), id: \.offset) { _, mark in
                switch mark {
                case .card(let words): CanvasCard(canvas: canvas, words: words, isDrawing: canvas.isAgentDrawing)
                case .line(let words): CanvasLine(canvas: canvas, words: words)
                case .note(let words): Text(words)
                }
            }
        }
        .foregroundStyle(Color.secondary)
        .background(Above())
    }

    /// Its height changes above what somebody reads, as a card becomes a line. What they read stays in place.
    private struct Above: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView { Mark() }
        func updateNSView(_ view: NSView, context: Context) {}

        final class Mark: NSView {
            override func setFrameSize(_ size: NSSize) {
                let before = frame.height
                super.setFrameSize(size)
                guard before > 0, size.height != before, let scroll = enclosingScrollView, let content = scroll.documentView else { return }
                let clip = scroll.contentView
                // SwiftUI itself stays at the lower end.
                guard convert(NSPoint(x: 0, y: before), to: content).y <= clip.bounds.minY, content.frame.height - clip.bounds.maxY > 2 else { return }
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + size.height - before))
                scroll.reflectScrolledClipView(clip)
            }
            override var isFlipped: Bool { true }
        }
    }
}

/// An earlier card.
struct CanvasLine: View {
    let canvas: OpenCanvas
    let words: String

    var body: some View {
        Button(action: canvas.open) { Label(words, systemImage: "scribble").contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }
}
