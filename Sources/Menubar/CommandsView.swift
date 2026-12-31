import SwiftUI

/// An agent's CMD tab: the last commands that ran in its folder with their output, and the box for the next one.
struct CommandsView: View {
    @ObservedObject var commands: AtemSessionCommands
    let session: String
    let host: String
    /// Another device's name, where it has one.
    let device: (String) -> String?
    let sendToAgent: (AtemSessionCommands.Run) -> Void
    @State private var places = CommandPlaces()

    private var page: AtemSessionCommands.Page { commands.page(session) }

    var body: some View {
        let runs = page.runs
        VStack(spacing: 0) {
            // Only the page's real width may reach the cards: the window asks for its smallest size with others, and a long
            // output would be laid out for each.
            GeometryReader { _ in
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(runs) { run in
                            CommandCard(run: run, device: device(run.info.deviceId), isReady: commands.isReady,
                                stop: { commands.stop(run.id, session) }, sendToAgent: { sendToAgent(run) })
                                .background(CommandPlace(id: run.id, isLast: run.id == runs.last?.id, places: places))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 22).padding(.bottom, 14)
                    .background(CommandScroll(places: places) { commands.appeared($0, session) })
                }
                .modifier(NoScrollEdge())
            }
            Divider()
            box
        }
        .onAppear { commands.show(session) }
        .onDisappear { commands.hide(session) }
        .sheet(item: Binding(get: { commands.question?.run == nil || commands.question?.isInChat == true ? nil : commands.question }, set: { if $0 == nil { commands.cancelQuestion() } })) {
            CommandSheet(commands: commands, question: $0, host: host)
        }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                Text("$").font(.system(size: 13, design: .monospaced)).foregroundStyle(.secondary).padding(.leading, 4).padding(.bottom, 5)
                    .accessibilityHidden(true)
                MessageBox(placeholder: "Command on \(host)", text: Binding(get: { page.draft }, set: { commands.type($0, session) }),
                    send: { commands.askToRun(session) }, isCommand: true)
                    .disabled(page.sent != nil)
                    .accessibilityLabel("Command on \(host)")
                Button { commands.askToRun(session) } label: {
                    Image(systemName: "play").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .frame(width: 26, height: 26).background(Color(WindowLook.chosenItem), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain).help("Run").accessibilityLabel("Run")
                .disabled(!commands.canRun(session))
                .opacity(commands.canRun(session) ? 1 : 0.45)
            }
            if let hint = commands.hint(session, host: host) {
                Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }
}

/// "$ git status --short", how it went, what it wrote, and what one can do with it.
struct CommandCard: View {
    let run: AtemSessionCommands.Run
    let device: String?
    let isReady: Bool
    let stop: () -> Void
    let sendToAgent: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("$ " + run.info.text).font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if run.isRunning { TimelineView(.periodic(from: .now, by: 1)) { _ in state } } else { state }
                }
                .font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(run.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .fixedSize()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color(WindowLook.card))
            if run.output != AtemCommandOutput() {
                line
                CommandOutputText(output: run.output)
            }
            line
            HStack(spacing: 16) {
                if run.isRunning {
                    Button("Stop", action: stop).disabled(!isReady || run.isStopping)
                } else {
                    Button("Send to Agent", action: sendToAgent).disabled(!run.isRead)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AtemSessionCommands.text(run), forType: .string)
                    }
                    .disabled(!run.isRead)
                }
            }
            .buttonStyle(CommandCardButton())
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(WindowLook.line)))
    }

    private var state: some View {
        Text((device.map { "from \($0) · " } ?? "") + run.state(at: ProcessInfo.processInfo.systemUptime))
    }

    private var line: some View { Rectangle().fill(Color(WindowLook.line)).frame(height: 1) }
}

private struct CommandCardButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovers = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12.5))
            .foregroundStyle(isEnabled && (hovers || configuration.isPressed) ? .primary : .secondary)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .onHover { hovers = $0 }
    }
}

/// The owner reads here what is signed: a command as a whole, or that commands are turned on.
struct CommandSheet: View {
    @ObservedObject var commands: AtemSessionCommands
    let question: AtemSessionCommands.Question
    let host: String
    @State private var scrolls = false
    private static let textHeight: CGFloat = 320

    private var text: String? { question.run?.text }
    private var isLong: Bool { text.map { $0.count > 60 || $0.contains("\n") } == true }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "touchid").font(.system(size: 36, weight: .light)).foregroundStyle(.red).padding(.bottom, 9)
                .accessibilityHidden(true)
            Text(text == nil ? "Let Astation run commands on \(host)?" : "Run this on \(host)?")
                .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let text {
                VStack(spacing: 6) {
                    ScrollView {
                        CommandText(text: text, isCentered: !isLong)
                            .onGeometryChange(for: Bool.self) { $0.size.height > Self.textHeight } action: { scrolls = $0 }
                    }
                    .scrollIndicatorsFlash(onAppear: true)
                    .frame(maxHeight: Self.textHeight).fixedSize(horizontal: false, vertical: true)
                    .background(Color(WindowLook.chip), in: RoundedRectangle(cornerRadius: 7))
                    if scrolls { Text(question.length).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 9)
            }
            if let more = question.run == nil ? RunCommandsRow.integrations : question.agentsPart {
                Text(more).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(EdgeInsets(top: text == nil ? 6 : 0, leading: 0, bottom: 6, trailing: 0))
            }
            VStack(spacing: 7) {
                Button { Task { await commands.confirm(question) } } label: { Text("Touch ID").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                Button { commands.cancelQuestion() } label: { Text("Cancel").frame(maxWidth: .infinity) }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.large)
            .disabled(commands.isConfirming)
            .padding(.top, 7)
        }
        .padding(EdgeInsets(top: 18, leading: 18, bottom: 14, trailing: 18))
        .frame(width: isLong ? 480 : 270)
        .background(Color(WindowLook.page))
    }
}

/// The switch on the host's page. Only a manager has it, and only while the host says whether commands are on.
struct RunCommandsRow: View {
    @ObservedObject var commands: AtemSessionCommands
    let host: String

    static let integrations = "Integrations with all five permissions can then also run commands with ! in a chat, without asking you each time."

    var body: some View {
        if commands.isReady, commands.manages {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Run Commands").fontWeight(.semibold)
                    Text("Adds a CMD tab to this host’s agents. Each command you run asks for Touch ID. " + Self.integrations)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let note = commands.switchNote { Text(note).font(.caption).foregroundStyle(.red) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Run Commands", isOn: Binding(get: { commands.on == true },
                    set: { if $0 { commands.askToTurnOn() } else { commands.turnOff() } }))
                    .toggleStyle(.switch).labelsHidden().disabled(commands.isChanging)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .card()
            .padding(.horizontal, 22).padding(.bottom, 14)
            .sheet(item: Binding(get: { commands.question?.run == nil ? commands.question : nil }, set: { if $0 == nil { commands.cancelQuestion() } })) {
                CommandSheet(commands: commands, question: $0, host: host)
            }
        }
    }
}

// MARK: - Text

private extension NSParagraphStyle {
    /// Tabs as a terminal has them. Without it a tab far to the right breaks the line.
    static func command(_ font: NSFont) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        (style.tabStops, style.defaultTabInterval) = ([], font.maximumAdvancement.width * 8)
        return style
    }
}

private extension NSTextView {
    /// Text to read and copy, as tall as it is.
    static func command(inset: NSSize, label: String) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = inset
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.isVerticallyResizable = false
        view.setAccessibilityLabel(label)
        return view
    }

    func size(width: CGFloat) -> CGSize? {
        guard let container = textContainer, let layout = layoutManager else { return nil }
        container.size = NSSize(width: width - textContainerInset.width * 2, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        // A last line break doesn't make an empty line.
        let last = layout.extraLineFragmentTextContainer == nil ? 0 : layout.extraLineFragmentRect.height
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height - last) + textContainerInset.height * 2)
    }
}

/// The command as the owner confirms it, left to right in every language. SwiftUI's text goes by the first letter, and
/// would show the end of such a line first. Several lines have a number each, so that a wrapped line can't pass for a new
/// one, nor a new one for the end of a comment.
struct CommandText: NSViewRepresentable {
    let text: String
    let isCentered: Bool

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView.command(inset: NSSize(width: 9, height: 7), label: "Command")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), style = NSParagraphStyle.command(font)
        (style.baseWritingDirection, style.alignment) = (.leftToRight, isCentered ? .center : .left)
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else {
            view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: plain))
            return view
        }
        let digits = String(lines.count).count
        style.headIndent = ceil(CGFloat(digits + 2) * font.maximumAdvancement.width)
        style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
        let numbered = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let number = String(index + 1), space = String(repeating: " ", count: digits - number.count)
            numbered.append(NSAttributedString(string: (index == 0 ? "" : "\n") + space + number + "\t",
                attributes: plain.merging([.foregroundColor: NSColor.secondaryLabelColor]) { $1 }))
            numbered.append(NSAttributedString(string: String(line), attributes: plain))
        }
        view.textStorage?.setAttributedString(numbered)
        // The numbers aren't the command's: nothing to copy here.
        view.isSelectable = false
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > view.textContainerInset.width * 2, width.isFinite else { return nil }
        return view.size(width: width)
    }
}

/// A run's output. An AppKit text view, because it lays out only what is new and draws only what is on the screen: 256 KB
/// of it are nothing special.
struct CommandOutputText: NSViewRepresentable {
    static let inset = NSSize(width: 12, height: 9)
    private static let style: [NSAttributedString.Key: Any] = {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), lines = NSParagraphStyle.command(font)
        (lines.minimumLineHeight, lines.maximumLineHeight, lines.lineBreakMode) = (18, 18, .byWordWrapping)
        return [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: lines, .baselineOffset: 2]
    }()

    let output: AtemCommandOutput

    final class Coordinator {
        fileprivate var shown = AtemCommandOutput()
        fileprivate var size: CGSize?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView { .command(inset: Self.inset, label: "Output") }

    func updateNSView(_ view: NSTextView, context: Context) {
        let shown = context.coordinator.shown
        guard output != shown, let storage = view.textStorage else { return }
        context.coordinator.shown = output
        context.coordinator.size = nil
        if output.leftOut == shown.leftOut, let more = String(output.text.utf8.dropFirst(shown.text.utf8.count)) {
            storage.append(NSAttributedString(string: more, attributes: Self.style))
        } else {
            storage.setAttributedString(NSAttributedString(string: output.text, attributes: Self.style))
            guard let gap = output.gap else { return }
            let start = (output.head as NSString).length + (output.head.isEmpty || output.head.hasSuffix("\n") ? 0 : 1)
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: start, length: (gap as NSString).length))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        let known = context.coordinator.size
        guard let width = proposal.width, width > Self.inset.width * 2, width.isFinite else { return known }
        if let known, known.width == width { return known }
        context.coordinator.size = view.size(width: width)
        return context.coordinator.size
    }
}

// MARK: - Scrolling

/// The cards of one page, as the views that know their places.
final class CommandPlaces {
    fileprivate weak var scroll: CommandScrollView?
    fileprivate let cards = NSHashTable<CommandPlaceView>.weakObjects()
}

private struct CommandPlace: NSViewRepresentable {
    let id: String
    let isLast: Bool
    let places: CommandPlaces

    func makeNSView(context: Context) -> CommandPlaceView {
        let view = CommandPlaceView()
        places.cards.add(view)
        return view
    }
    func updateNSView(_ view: CommandPlaceView, context: Context) { (view.id, view.isLast) = (id, isLast) }
}

fileprivate final class CommandPlaceView: NSView {
    var id = ""
    var isLast = false
}

private struct CommandScroll: NSViewRepresentable {
    let places: CommandPlaces
    let appeared: (String) -> Void

    func makeNSView(context: Context) -> CommandScrollView {
        let view = CommandScrollView(places)
        places.scroll = view
        return view
    }
    func updateNSView(_ view: CommandScrollView, context: Context) { view.appeared = appeared }
}

/// The page follows the output while it stands at its end. Otherwise what one reads stays in place, also when the output
/// of a card above it comes. SwiftUI's own anchor pulls the reader back to the end.
fileprivate final class CommandScrollView: NSView {
    var appeared: (String) -> Void = { _ in }
    private let places: CommandPlaces
    private var follows = true
    /// The lowest card on the screen: its end keeps its place, or its start when the end isn't there or may still grow.
    private weak var card: CommandPlaceView?
    private var (byEnd, offset) = (false, CGFloat(0))
    private var told: Set<String> = []

    init(_ places: CommandPlaces) { self.places = places; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard window != nil, let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(look), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
    }

    @objc private func resized() { needsLayout = true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsLayout = true
    }

    /// After the page has laid out its cards.
    override func layout() {
        super.layout()
        guard let scroll = enclosingScrollView, let page = scroll.documentView else { return }
        let clip = scroll.contentView, end = max(0, page.frame.height - clip.bounds.height)
        var y = clip.bounds.minY
        if follows { y = end } else if let card, let place = place(card, on: page) { y = min(max(0, (byEnd ? place.maxY : place.minY) - offset), end) }
        if abs(y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        look()
    }

    private func place(_ card: NSView, on page: NSView) -> NSRect? {
        card.window == nil ? nil : page.convert(card.convert(card.bounds, to: nil), from: nil)
    }

    @objc private func look() {
        guard let scroll = enclosingScrollView, let page = scroll.documentView else { return }
        let seen = scroll.contentView.bounds
        follows = seen.maxY >= page.frame.height - 2
        let cards = places.cards.allObjects.compactMap { card in place(card, on: page).map { (card, $0) } }
            .filter { $1.maxY > seen.minY && $1.minY < seen.maxY }.sorted { $0.1.minY > $1.1.minY }
        if let (lowest, place) = cards.first {
            card = lowest
            byEnd = !lowest.isLast && place.maxY <= seen.maxY
            offset = (byEnd ? place.maxY : place.minY) - seen.minY
        }
        let new = cards.map(\.0.id).filter { told.insert($0).inserted }
        if !new.isEmpty { DispatchQueue.main.async { [weak self] in new.forEach { self?.appeared($0) } } }
    }
}
