import SwiftUI

/// The canvas's window. It opens over the Agents window and closes with its chat.
final class CanvasWindowController: NSWindowController, NSWindowDelegate {
    private let canvas: OpenCanvas
    private weak var terminal: AgentTerminalController?
    private weak var agents: NSWindow?
    /// The owner may move it on this one.
    private var screen: NSScreen?

    init(terminal: AgentTerminalController, over agents: NSWindow) {
        (canvas, self.terminal, self.agents) = (terminal.canvas, terminal, agents)
        let window = NSWindow(contentViewController: NSHostingController(rootView: CanvasView(terminal)))
        window.title = "Canvas"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = WindowLook.page
        window.setContentSize(NSSize(width: 760, height: 600))
        // An AI may ask how high the paper is before the owner has seen it.
        window.layoutIfNeeded()
        let steps = NSTitlebarAccessoryViewController(), buttons = NSHostingView(rootView: CanvasSteps(canvas: terminal.canvas))
        buttons.frame.size = buttons.fittingSize
        (steps.layoutAttribute, steps.view) = (.trailing, buttons)
        window.addTitlebarAccessoryViewController(steps)
        super.init(window: window)
        window.delegate = self
        canvas.showWindow = { [weak self] isOpen in isOpen ? self?.showAndFocus() : self?.close() }
    }

    required init?(coder: NSCoder) { nil }

    private func showAndFocus() {
        guard let window else { return }
        if !window.isVisible, !window.isMiniaturized, let agents {
            var frame = window.frame, room = agents.frame
            let talks = terminal?.talk.isShown == true
            if talks { room.size.width -= ExplainPanel.width }
            if screen == nil || screen != agents.screen {
                screen = agents.screen
                frame.origin = NSPoint(x: (room.midX - frame.width / 2).rounded(), y: (room.midY - frame.height / 2).rounded())
            }
            // One wants to draw and see the discussion.
            if talks, frame.intersects(agents.frame), frame.maxX > room.maxX {
                frame.origin.x = max(room.maxX - frame.width, agents.screen?.visibleFrame.minX ?? 0)
            }
            window.setFrame(window.constrainFrameRect(frame, to: agents.screen), display: false)
        }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        canvas.close()
        return false
    }
}

/// One step back and one forward, in the window's title bar.
struct CanvasSteps: View {
    @ObservedObject var canvas: OpenCanvas

    var body: some View {
        HStack(spacing: 6) {
            step("One step back", "arrow.uturn.backward", canvas.stepBack).disabled(!canvas.canStepBack)
            step("One step forward", "arrow.uturn.forward", canvas.stepForward).disabled(!canvas.canStepForward)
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

struct CanvasView: View {
    @ObservedObject private var terminal: AgentTerminalController
    @ObservedObject private var canvas: OpenCanvas
    @ObservedObject private var files: ChatFileBox

    init(_ terminal: AgentTerminalController) { (self.terminal, canvas, files) = (terminal, terminal.canvas, terminal.files) }

    var body: some View {
        let agent = AgentAuthText.provider(terminal.opened?.kind ?? "the agent")
        VStack(spacing: 0) {
            line
            CanvasPeople(talk: terminal.talk, shared: terminal.sharedCanvas, canvas: canvas)
            if let drawer = canvas.drawer {
                drew(drawer, drawer == .voice ? "The voice AI" : agent)
                line
            }
            CanvasBoard(canvas: canvas) { CanvasNames(talk: terminal.talk, shared: terminal.sharedCanvas, canvas: canvas, agent: agent) }
                .frame(minWidth: 540, minHeight: 240)
            line
            CanvasTools(canvas: canvas).padding(.top, 9).padding(.bottom, 3)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(files.notes, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(.secondary) }
                HStack(alignment: .bottom, spacing: 8) {
                    MessageBox(placeholder: "What should \(agent) do?", text: $terminal.prompt, send: send)
                        .accessibilityLabel("What should \(agent) do with it?")
                    Button("Send to \(agent)", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!terminal.canSendCanvas)
                }
            }
            .padding(EdgeInsets(top: 8, leading: 14, bottom: 13, trailing: 14))
        }
        .background(Color(WindowLook.page))
    }

    private var line: some View { Color(WindowLook.line).frame(height: 1) }

    private func send() { Task { await terminal.sendCanvas() } }

    private func drew(_ maker: CanvasThing.Maker, _ name: String) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if canvas.isDrawing { BeatingDot() } else { Circle().fill(Color(CanvasThing.Ink.purple.color)).frame(width: 7, height: 7) }
                Text(canvas.isDrawing ? "\(name) is drawing" : OpenCanvas.drew(name, canvas.canvas.things.count { $0.by == maker }))
            }
            .padding(.horizontal, 11).padding(.vertical, 3)
            .background(Color(WindowLook.chip), in: Capsule())
            if !canvas.isDrawing {
                Button("Take Back", action: canvas.takeBack)
                    .buttonStyle(.plain).fontWeight(.medium).foregroundStyle(Color.accentColor)
                    .help("Remove everything \(name) drew")
            }
        }
        .font(.system(size: 12))
        .frame(height: 36)
    }
}

/// The paper with everything that stands on it.
struct CanvasBoard<Names: View>: View {
    @ObservedObject var canvas: OpenCanvas
    @ViewBuilder let names: () -> Names

    var body: some View {
        CanvasArea(canvas: canvas)
            .overlay(content: names)
            .overlay {
                if let thing = canvas.selection, !canvas.isBusy, !canvas.isWaiting { BarPlace(thing: thing, canvas: canvas) { CanvasBar(canvas: canvas, thing: thing) } }
            }
            .overlay(alignment: .bottom) { panel.padding(.bottom, 6) }
    }

    @ViewBuilder private var panel: some View {
        switch canvas.panel {
        case .line: HStack(spacing: 2) { LineChoices(canvas: canvas) }.dark()
        case .emoji: EmojiPicker(canvas: canvas).dark().opacity(canvas.isBusy ? 0 : 1)
        case nil: EmptyView()
        }
    }
}

private struct CanvasArea: NSViewRepresentable {
    @ObservedObject var canvas: OpenCanvas

    func makeNSView(context: Context) -> CanvasPaper { CanvasPaper(canvas) }
    func updateNSView(_ view: CanvasPaper, context: Context) {
        view.needsDisplay = true
        view.window?.invalidateCursorRects(for: view)
    }
}

// MARK: - The row under the paper

struct CanvasTools: View {
    @ObservedObject var canvas: OpenCanvas
    /// In a session, whose window has no other place for these: the steps come first and this last.
    var save: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 9) {
            if save != nil {
                tool("One step back", isOn: false, action: canvas.stepBack) { Image(systemName: "arrow.uturn.backward") }.disabled(!canvas.canStepBack)
                tool("One step forward", isOn: false, action: canvas.stepForward) { Image(systemName: "arrow.uturn.forward") }.disabled(!canvas.canStepForward)
                line
            }
            tool("Select, move and resize", isOn: canvas.tool == .select) { canvas.use(.select) } label: { Image(systemName: "cursorarrow") }
            ForEach(canvas.pens, id: \.self) { ink in
                tool("\(ink.rawValue.capitalized) pen", isOn: canvas.shownInk == ink) { canvas.use(ink) } label: {
                    // The black one would be lost on a dark window.
                    Circle().fill(Color(ink.color))
                        .overlay(Circle().inset(by: -0.5).stroke(Color.primary.opacity(colorScheme == .dark ? 0.4 : 0.13)))
                        .frame(width: 18, height: 18)
                }
            }
            tool("Line", isOn: canvas.panel == .line) { toggle(.line) } label: { LineSample(wide: canvas.shownWide, dash: canvas.shownDash) }
                .accessibilityValue("\(canvas.shownWide.rawValue), \(canvas.shownDash.rawValue)")
            tool("Eraser", isOn: canvas.tool == .eraser) { canvas.use(.eraser) } label: { Image(systemName: "eraser") }
            if canvas.me == .owner {
                tool("Clear", isOn: false, action: canvas.clear) { Image(systemName: "trash") }.disabled(canvas.canvas.things.isEmpty)
            }
            line
            shape("Rectangle", .box, "rectangle")
            shape("Circle", .circle, "oval")
            shape("Arrow", .arrow, "arrow.up.right")
            shape("Text", .text, "textformat", isOn: canvas.tool == .text)
            tool("Emoji", isOn: canvas.panel == .emoji) { toggle(.emoji) } label: { Image(systemName: "face.smiling") }
            if let save {
                line
                tool("Save as a picture", isOn: false, action: save) { Image(systemName: "square.and.arrow.down") }.disabled(canvas.canvas.things.isEmpty)
            }
        }
        .font(.system(size: 14))
        .disabled(canvas.isWaiting)
    }

    private var line: some View { Color(WindowLook.line).frame(width: 1, height: 18).padding(.horizontal, 3) }

    private func toggle(_ panel: OpenCanvas.Panel) {
        canvas.finish()
        canvas.panel = canvas.panel == panel ? nil : panel
    }

    private func shape(_ name: String, _ shape: OpenCanvas.Shape, _ symbol: String, isOn: Bool = false) -> some View {
        tool(name, isOn: isOn) { canvas.press(shape) } label: { Image(systemName: symbol) }
            .overlay(ShapeHandle(canvas: canvas, shape: shape))
    }

    private func tool(_ name: String, isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label().frame(width: 28, height: 28).contentShape(Circle())
                .overlay { if isOn { Circle().inset(by: -1).stroke(Color(WindowLook.chosenItem), lineWidth: 2) } }
        }
        .buttonStyle(.plain)
        .help(name).accessibilityLabel(name).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Takes the mouse for a shape's button: a drag brings the shape onto the paper, a press puts it in the middle.
private struct ShapeHandle: NSViewRepresentable {
    let canvas: OpenCanvas
    let shape: OpenCanvas.Shape

    func makeNSView(context: Context) -> HandleView { HandleView(canvas, shape) }
    func updateNSView(_ view: HandleView, context: Context) {}

    final class HandleView: NSView {
        private let canvas: OpenCanvas
        private let shape: OpenCanvas.Shape
        private var start: NSPoint?
        private var isHeld = false

        init(_ canvas: OpenCanvas, _ shape: OpenCanvas.Shape) {
            (self.canvas, self.shape) = (canvas, shape)
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        /// As the other buttons do in a window that isn't in front.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) { (start, isHeld) = (event.locationInWindow, false) }

        override func mouseDragged(with event: NSEvent) {
            guard let paper = canvas.paperView else { return }
            if isHeld { paper.mouseDragged(with: event) }
            else if paper.isOver(event) {
                isHeld = true
                paper.hold(canvas.make(shape, at: paper.place(event)), isTyped: shape == .text, event)
            }
        }

        override func mouseUp(with event: NSEvent) {
            let place = event.locationInWindow, isPress = start.map { hypot(place.x - $0.x, place.y - $0.y) < 8 } == true
            if canvas.panel == .emoji { canvas.panel = nil }
            if isHeld { canvas.paperView?.mouseUp(with: event) } else if isPress { canvas.press(shape) }
            (start, isHeld) = (nil, false)
        }
    }
}

private struct EmojiPicker: View {
    static let all = """
        👍 👎 👏 🙏 💪 👀 🤔 😀 😂 😍 😎 😢 😡 🎉 ❤️ ⭐ 🔥 ✅ ❌ ❓ ❗ ⚠️ 💡 🐛 🚀 🔒 🔑 📌 📎 🔍 📱 💻 🌐 ☁️ 📦 📁 ⚙️ 🔧 🔔 ✉️ 💬 👤 👥 🤖 ⏰ 📅 💰 🎯
        """.components(separatedBy: " ")

    let canvas: OpenCanvas

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 0), count: 12), spacing: 0) {
            ForEach(Self.all, id: \.self) { emoji in
                Button { press(emoji) } label: { Text(emoji).font(.system(size: 21)).frame(width: 36, height: 36) }
                    .buttonStyle(.plain)
                    .overlay(ShapeHandle(canvas: canvas, shape: .emoji(emoji)))
            }
        }
        .fixedSize()
        .padding(4)
    }

    private func press(_ emoji: String) {
        canvas.panel = nil
        canvas.press(.emoji(emoji))
    }
}

// MARK: - The dark bar and what is on it

/// What the owner can do with the selected thing.
private struct CanvasBar: View {
    @ObservedObject var canvas: OpenCanvas
    let thing: CanvasThing

    var body: some View {
        HStack(spacing: 2) {
            if thing.kind != .line {
                word(thing.words == nil ? "Words" : "Change Words") { canvas.paperView?.type(into: thing) }
                bar
            }
            if thing.kind == .arrow {
                ForEach(CanvasThing.Form.allCases, id: \.self) { form in
                    choice(form.name, isOn: (thing.form ?? .straight) == form) { canvas.use(form) } label: { Image(systemName: form.symbol).font(.system(size: 12.5, weight: .medium)) }
                }
                bar
            }
            if thing.kind != .words {
                LineChoices(canvas: canvas)
                bar
            }
            word("Delete") { canvas.remove([thing.id]) }
        }
        .dark()
    }

    private var bar: some View { Separator() }

    private func word(_ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(name).font(.system(size: 13)).padding(.horizontal, 9).frame(height: 28).contentShape(Rectangle()) }.buttonStyle(.plain)
    }
}

/// Thin, medium and thick, and the three styles.
private struct LineChoices: View {
    @ObservedObject var canvas: OpenCanvas

    var body: some View {
        ForEach(CanvasThing.Wide.allCases, id: \.self) { wide in
            choice(wide.rawValue.capitalized, isOn: canvas.shownWide == wide) { canvas.use(wide) } label: { LineSample(wide: wide, dash: .solid) }
        }
        Separator()
        ForEach(CanvasThing.Dash.allCases, id: \.self) { dash in
            choice("\(dash.rawValue.capitalized) Line", isOn: canvas.shownDash == dash) { canvas.use(dash) } label: { LineSample(wide: .medium, dash: dash) }
        }
    }
}

private struct Separator: View {
    var body: some View { Color.white.opacity(0.22).frame(width: 1, height: 20).padding(.horizontal, 3) }
}

private func choice(_ name: String, isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
    Button(action: action) {
        label().frame(width: 30, height: 28).contentShape(Rectangle())
            .background(isOn ? Color(CanvasThing.Ink.blue.color) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
    .buttonStyle(.plain)
    .help(name).accessibilityLabel(name).accessibilityAddTraits(isOn ? .isSelected : [])
}

/// A short line, as thick and in the style it stands for.
private struct LineSample: View {
    let wide: CanvasThing.Wide
    let dash: CanvasThing.Dash

    var body: some View {
        let width: CGFloat = switch wide { case .thin: 1.2; case .medium: 2.4; case .thick: 5 }
        let lengths: [CGFloat] = switch dash { case .solid: []; case .dashed: [3 + width / 2, 2 + width]; case .dotted: [0.1, 2 + width] }
        Path { path in
            path.move(to: CGPoint(x: 1 + width / 2, y: 10))
            path.addLine(to: CGPoint(x: 19 - width / 2, y: 10))
        }
        .stroke(style: StrokeStyle(lineWidth: width, lineCap: .round, dash: lengths))
        .frame(width: 20, height: 20)
    }
}

private extension CanvasThing.Form {
    var name: String {
        switch self {
        case .straight: "Arrow"
        case .elbow: "Elbow Arrow"
        case .double: "Double-headed Arrow"
        case .twoWay: "Two-way Arrows"
        case .circular: "Circular Arrow"
        }
    }

    var symbol: String {
        switch self {
        case .straight: "arrow.up.right"
        case .elbow: "arrow.turn.down.right"
        case .double: "arrow.left.and.right"
        case .twoWay: "arrow.left.arrow.right"
        case .circular: "arrow.clockwise"
        }
    }
}

private extension View {
    /// Dark in both looks, as it stands on white paper.
    func dark() -> some View {
        padding(3)
            .foregroundStyle(.white)
            .background(Color(WindowLook.rgb(0x26262A)), in: RoundedRectangle(cornerRadius: 9))
            .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
            .fixedSize()
    }
}

/// Puts the bar over the selected thing, or under it where there is no room.
private struct BarPlace: Layout {
    let thing: CanvasThing
    let canvas: OpenCanvas

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let paper = canvas.paper(in: bounds.size), scale = paper.width / 1000
        let rect = canvas.sheet.rect(thing).applying(CGAffineTransform(scaleX: scale, y: scale)).offsetBy(dx: paper.minX, dy: 0)
        for bar in subviews {
            let size = bar.sizeThatFits(.unspecified), over = rect.minY - 14 - size.height
            let x = max(4, min(bounds.width - size.width - 4, rect.midX - size.width / 2))
            let y = over >= 4 ? over : max(4, min(bounds.height - size.height - 4, rect.maxY + 14))
            bar.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: .unspecified)
        }
    }
}
