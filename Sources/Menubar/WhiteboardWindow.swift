import SwiftUI

/// The whiteboard's window. It opens over the Agents window and closes with its chat.
final class WhiteboardWindowController: NSWindowController, NSWindowDelegate {
    private let whiteboard: Whiteboard
    private weak var agents: NSWindow?
    /// The owner may move it on this one.
    private var screen: NSScreen?

    init(terminal: AgentTerminalController, over agents: NSWindow) {
        (whiteboard, self.agents) = (terminal.whiteboard, agents)
        let window = NSWindow(contentViewController: NSHostingController(rootView: WhiteboardView(terminal)))
        window.title = "Whiteboard"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = WindowLook.page
        window.setContentSize(NSSize(width: 760, height: 600))
        let steps = NSTitlebarAccessoryViewController(), buttons = NSHostingView(rootView: WhiteboardSteps(whiteboard: terminal.whiteboard))
        buttons.frame.size = buttons.fittingSize
        (steps.layoutAttribute, steps.view) = (.trailing, buttons)
        window.addTitlebarAccessoryViewController(steps)
        super.init(window: window)
        window.delegate = self
        whiteboard.show = { [weak self] isOpen in isOpen ? self?.showAndFocus() : self?.close() }
    }

    required init?(coder: NSCoder) { nil }

    private func showAndFocus() {
        guard let window else { return }
        if !window.isVisible, !window.isMiniaturized, let agents, screen == nil || screen != agents.screen {
            screen = agents.screen
            let size = window.frame.size
            let over = NSRect(origin: NSPoint(x: (agents.frame.midX - size.width / 2).rounded(), y: (agents.frame.midY - size.height / 2).rounded()), size: size)
            window.setFrame(window.constrainFrameRect(over, to: screen), display: false)
        }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        whiteboard.close()
        return false
    }
}

/// One step back and one forward, in the window's title bar.
struct WhiteboardSteps: View {
    @ObservedObject var whiteboard: Whiteboard

    var body: some View {
        HStack(spacing: 6) {
            step("One step back", "arrow.uturn.backward", whiteboard.stepBack).disabled(!whiteboard.canStepBack)
            step("One step forward", "arrow.uturn.forward", whiteboard.stepForward).disabled(!whiteboard.canStepForward)
        }
        .padding(.trailing, 10)
    }

    private func step(_ name: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name).accessibilityLabel(name)
    }
}

struct WhiteboardView: View {
    @ObservedObject private var terminal: AgentTerminalController
    @ObservedObject private var whiteboard: Whiteboard
    @ObservedObject private var files: ChatFileBox
    @Environment(\.colorScheme) private var colorScheme

    init(_ terminal: AgentTerminalController) { (self.terminal, whiteboard, files) = (terminal, terminal.whiteboard, terminal.files) }

    var body: some View {
        let agent = AgentAuthText.provider(terminal.opened?.kind ?? "the agent")
        VStack(spacing: 0) {
            line
            PaperArea(whiteboard: whiteboard).frame(minWidth: 420, minHeight: 240)
            line
            HStack(spacing: 9) {
                ForEach(Drawing.Ink.pens, id: \.self) { ink in
                    tool("\(ink.rawValue.capitalized) pen", isOn: whiteboard.ink == ink) { whiteboard.ink = ink } label: {
                        // The black one would be lost on a dark window.
                        Circle().fill(Color(ink.color))
                            .overlay(Circle().inset(by: -0.5).stroke(Color.primary.opacity(colorScheme == .dark ? 0.4 : 0.13)))
                            .frame(width: 18, height: 18)
                    }
                }
                Color(WindowLook.line).frame(width: 1, height: 18).padding(.horizontal, 3)
                tool("Eraser", isOn: whiteboard.ink == .white) { whiteboard.ink = .white } label: { Image(systemName: "eraser") }
                tool("Clear", isOn: false, action: whiteboard.clear) { Image(systemName: "trash") }.disabled(whiteboard.drawing.isEmpty || whiteboard.isSending)
            }
            .font(.system(size: 14))
            .padding(.top, 9).padding(.bottom, 3)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(files.notes, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(.secondary) }
                HStack(alignment: .bottom, spacing: 8) {
                    MessageBox(placeholder: "What should \(agent) do?", text: $terminal.prompt, send: send)
                        .accessibilityLabel("What should \(agent) do with it?")
                    Button("Send to \(agent)", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!terminal.canSendDrawing)
                }
            }
            .padding(EdgeInsets(top: 8, leading: 14, bottom: 13, trailing: 14))
        }
        .background(Color(WindowLook.page))
    }

    private var line: some View { Color(WindowLook.line).frame(height: 1) }

    private func send() { Task { await terminal.sendDrawing() } }

    private func tool(_ name: String, isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label().frame(width: 28, height: 28).contentShape(Circle())
                .overlay { if isOn { Circle().inset(by: -1).stroke(Color(WindowLook.chosenItem), lineWidth: 2) } }
        }
        .buttonStyle(.plain)
        .help(name).accessibilityLabel(name).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct PaperArea: NSViewRepresentable {
    @ObservedObject var whiteboard: Whiteboard

    func makeNSView(context: Context) -> PaperView { PaperView(whiteboard) }
    func updateNSView(_ view: PaperView, context: Context) { view.needsDisplay = true }
}

/// The paper. A line is only here until its end, so SwiftUI has nothing to do while one draws.
final class PaperView: NSView {
    private let whiteboard: Whiteboard
    private var line: Drawing.Line?
    /// The finished lines: painting some hundred of them again with every move would lag.
    private var sheet: (paper: CGContext, lines: [Drawing.Line])?

    init(_ whiteboard: Whiteboard) {
        self.whiteboard = whiteboard
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Drawing")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        whiteboard.room = size
        needsDisplay = true
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    // MARK: - The pen

    override func mouseDown(with event: NSEvent) {
        guard !whiteboard.isSending else { return }
        line = Drawing.Line(ink: whiteboard.ink, at: [])
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let paper = whiteboard.paper, place = convert(event.locationInWindow, from: nil)
        guard line != nil, paper.width > 0 else { return }
        let point = CGPoint(x: min(max((place.x - paper.minX) / paper.width, Drawing.edge), 1 - Drawing.edge),
            y: min(max(place.y / paper.width, Drawing.edge), paper.height / paper.width - Drawing.edge))
        guard line?.at.last != point else { return }
        line?.at.append(point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if let line, !line.at.isEmpty { whiteboard.add(line) }
        line = nil
    }

    // MARK: - Painting

    override func draw(_ dirty: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let paper = whiteboard.paper
        WindowLook.line.setFill()
        bounds.fill()
        if let lines = finished(on: paper) {
            context.saveGState()
            context.translateBy(x: paper.minX, y: paper.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(lines, in: CGRect(origin: .zero, size: paper.size))
            context.restoreGState()
        }
        if let line {
            context.saveGState()
            context.clip(to: paper)
            context.translateBy(x: paper.minX, y: 0)
            line.paint(in: context, width: paper.width)
            context.restoreGState()
        } else if whiteboard.drawing.isEmpty {
            let hint = NSAttributedString(string: "Draw here", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: WindowLook.rgb(0x9A9AA2)])
            let size = hint.size()
            hint.draw(at: NSPoint(x: paper.midX - size.width / 2, y: paper.midY - size.height / 2))
        }
    }

    private func finished(on paper: NSRect) -> CGImage? {
        let pixels = convertToBacking(paper).size, lines = whiteboard.drawing.lines
        let isSame = sheet.map { $0.paper.width == Int(pixels.width.rounded()) && $0.paper.height == Int(pixels.height.rounded()) && lines.starts(with: $0.lines) }
        if isSame != true { sheet = Drawing.paper(pixels).map { ($0, []) } }
        guard let sheet else { return nil }
        lines.dropFirst(sheet.lines.count).forEach { $0.paint(in: sheet.paper, width: pixels.width) }
        self.sheet?.lines = lines
        return sheet.paper.makeImage()
    }
}
