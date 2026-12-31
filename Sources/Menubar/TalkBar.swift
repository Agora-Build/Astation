import AppKit
import AstationRemote
import Combine
import SwiftUI

/// The small bar of a discussion whose panel is closed. It stands above every window and never takes the keyboard.
@MainActor
final class TalkBarController {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
    }
    private final class Hosting: NSHostingView<TalkBar> {
        /// Another app can be in front.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private let talk: ChatTalk
    private let large: () -> Void
    private weak var window: NSWindow?
    private var panel: NSPanel?
    /// The owner moved it, so it comes back there.
    private var wasMoved = false
    private var watch: AnyCancellable?

    init(talk: ChatTalk, over window: NSWindow, large: @escaping () -> Void) {
        (self.talk, self.window, self.large) = (talk, window, large)
        watch = talk.$isSmall.removeDuplicates().sink { [weak self] small in
            if small { self?.show() } else { self?.panel?.orderOut(nil) }
        }
    }

    private func show() {
        let panel = panel ?? make()
        self.panel = panel
        if !wasMoved || panel.screen == nil, let window { panel.setFrameOrigin(Self.origin(of: panel.frame.size, over: window.frame)) }
        panel.orderFrontRegardless()
    }

    private func make() -> NSPanel {
        // Not deferred: a shared screen leaves it out by its window number, which it has from its start.
        let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setAccessibilityLabel("Real-time discussion")
        let bar = Hosting(rootView: TalkBar(talk: talk, large: large, moved: { [weak self] in self?.wasMoved = true },
            sized: { [weak self] in self?.resize(to: $0) }))
        panel.contentView = bar
        panel.setContentSize(bar.fittingSize)
        return panel
    }

    /// Its right end stays where it is.
    private func resize(to size: CGSize) {
        guard let panel, panel.frame.size != size else { return }
        panel.setFrame(NSRect(x: panel.frame.maxX - size.width, y: panel.frame.minY, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    /// Top right of the Agents window, below its title.
    static func origin(of size: NSSize, over window: NSRect) -> NSPoint {
        NSPoint(x: window.maxX - size.width - 14, y: window.maxY - size.height - 36)
    }
}

struct TalkBar: View {
    @ObservedObject var talk: ChatTalk
    let large: () -> Void
    var moved: () -> Void = {}
    var sized: (CGSize) -> Void = { _ in }

    var body: some View {
        Group {
            if case .talk(let live) = talk.page { LiveBar(talk: live, large: large, moved: moved, hide: talk.hide, end: talk.close) }
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { sized($0) }
    }
}

private struct LiveBar: View {
    @ObservedObject var talk: RemoteTalk
    let large: () -> Void
    let moved: () -> Void
    let hide: () -> Void
    let end: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 9) {
                TalkBars(isStill: talk.isMuted || talk.state != .on, count: 5, height: 14).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).fontWeight(.semibold)
                    if !talk.isOver { TalkTime(talk: talk) }
                }
            }
            .overlay { BarGrip(tapped: large, moved: moved) }
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityAction(.default, large)
            if !talk.isOver {
                MuteButton(talk: talk)
                RoundButton(symbol: "minus", name: "Hide", action: hide)
            }
            RoundButton(symbol: "arrow.up.left.and.arrow.down.right", name: "Make it large", action: large)
            RoundButton(symbol: "xmark", name: talk.isOver ? "Close" : "End", isRed: !talk.isOver, action: end)
        }
        .font(.system(size: 12.5))
        .padding(EdgeInsets(top: 6, leading: 15, bottom: 6, trailing: 7))
        .background { Capsule().fill(Color(WindowLook.line)); Capsule().fill(Color(WindowLook.page)).padding(1) }
    }

    private var title: String {
        talk.isOver ? "The discussion ended" : talk.entries.contains(where: \.waits) ? "Waiting for you" : "Discussion"
    }
}

struct TalkTime: View {
    @ObservedObject var talk: RemoteTalk

    var body: some View {
        Group {
            if let startedAt = talk.startedAt { Text(startedAt, style: .timer) } else { Text("0:00") }
        }
        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
    }
}

/// Moves the bar when it is dragged, and makes the discussion large when it is clicked.
private struct BarGrip: NSViewRepresentable {
    let tapped: () -> Void
    let moved: () -> Void

    func makeNSView(context: Context) -> Grip { Grip() }
    func updateNSView(_ grip: Grip, context: Context) { (grip.tapped, grip.moved) = (tapped, moved) }

    final class Grip: NSView {
        var tapped: () -> Void = {}
        var moved: () -> Void = {}
        private var pressed: NSEvent?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { pressed = event }
        override func mouseDragged(with event: NSEvent) {
            guard let start = pressed, hypot(event.locationInWindow.x - start.locationInWindow.x, event.locationInWindow.y - start.locationInWindow.y) > 3 else { return }
            pressed = nil
            moved()
            window?.performDrag(with: start)
        }
        override func mouseUp(with event: NSEvent) {
            guard pressed != nil else { return }
            pressed = nil
            tapped()
        }
    }
}
