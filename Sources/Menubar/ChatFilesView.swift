import SwiftUI

/// A file as the message box and the chat show it.
struct ChatFileItem: Identifiable, Equatable {
    let id: String
    let name: String
    let size: UInt64
    let isPicture: Bool
    /// In a message on the host.
    var sent: AgentChatFile?
    var isRemoved: Bool { sent?.removed == true }

    init(_ file: ChatFileDraft) { (id, name, size, isPicture) = (file.id, file.name, file.size, file.isPicture) }

    init(_ file: AgentChatFile) { (id, name, size, isPicture, sent) = (file.file_id, file.name, file.size, file.isPicture, file) }

    static let notFound = "Original file not found"

    /// Why a sent file doesn't open. Nil while nothing is known against it.
    func problem(_ failure: ChatFileFetcher.Outcome?, host: String) -> String? {
        switch failure {
        case .away: return "\(Self.notFound) and \(host) isn’t connected."
        case .damaged: return "This file didn’t arrive whole. Try again."
        case .notFound: return Self.notFound
        default: return isRemoved && ChatPictures.original(id) == nil ? Self.notFound : nil
        }
    }

    static func coming(_ percent: Int) -> Text { (Text("\(percent)% · ") + Text("Stop").underline()).monospacedDigit() }

    /// What a click does, for a screen reader.
    func action(_ percent: Int?) -> String { percent.map { "\(name), \($0) %, Stop" } ?? "Open \(name)" }

    private static let sizes: ByteCountFormatter = {
        let format = ByteCountFormatter()
        format.countStyle = .file
        format.allowsNonnumericFormatting = false
        return format
    }()

    static func size(_ bytes: UInt64) -> String { sizes.string(fromByteCount: Int64(clamping: bytes)) }

    /// Under a message that a real-time discussion sent.
    static let discussed = "From your discussion"

    /// "Files on Genie", for the files the host still has.
    static func place(_ files: [ChatFileItem], host: String) -> String? {
        let there = files.filter { !$0.isRemoved }
        return there.isEmpty ? nil : (there.count == 1 ? "File on " : "Files on ") + host
    }
}

extension ChatPictures {
    private final class Copy {
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
    }
    private static let copies: NSCache<NSString, Copy> = {
        let cache = NSCache<NSString, Copy>()
        cache.countLimit = 60
        return cache
    }()

    /// Its small copy is another one now.
    static func forget(_ id: String) { copies.removeObject(forKey: id as NSString) }

    /// The small copy of a file, read from the disk once.
    static func image(_ file: ChatFileItem) -> NSImage? {
        guard file.isPicture else { return nil }
        if let copy = copies.object(forKey: file.id as NSString) { return copy.image }
        let copy = Copy(url(file.id).flatMap { try? Data(contentsOf: $0) }.flatMap(NSImage.init(data:)))
        copies.setObject(copy, forKey: file.id as NSString)
        return copy.image
    }
}

private struct ChatFileCard: View {
    let file: ChatFileItem
    /// While the file is on its way here.
    var percent: Int?
    /// Why it doesn't open.
    var problem: String?
    var help: String?
    /// A click anywhere but on the ✕.
    var open: (() -> Void)?
    var remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            if let open {
                Button(action: open) { content.contentShape(Rectangle()) }.buttonStyle(.plain)
                    .accessibilityLabel(file.action(percent))
                    .accessibilityValue(percent == nil ? problem ?? ChatFileItem.size(file.size) : "")
            } else { content }
            if let remove {
                Button(action: remove) { Image(systemName: "xmark").font(.system(size: 9, weight: .medium)).padding(5).contentShape(Rectangle()) }
                    .buttonStyle(.plain).padding(.trailing, 4)
                    .help("Remove").accessibilityLabel("Remove \(file.name)")
            }
        }
        .font(.system(size: 12)).foregroundStyle(Color.primary)
        .overlay(alignment: .bottom) { percent.map(ComingBar.init) }
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .card()
        .help(help ?? file.name)
    }

    private var content: some View {
        HStack(spacing: 8) {
            if let image = ChatPictures.image(file) {
                Image(nsImage: image).resizable().scaledToFill()
                    .frame(width: 44, height: 30).clipShape(RoundedRectangle(cornerRadius: 5))
                    .padding(.vertical, -1).padding(.leading, -4)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: file.isPicture ? "photo" : "doc.text").font(.system(size: 14)).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).fontWeight(.semibold).truncationMode(.middle)
                (percent.map(ChatFileItem.coming) ?? Text(problem ?? ChatFileItem.size(file.size)))
                    .font(.system(size: 11)).foregroundStyle(Color.secondary)
                    .lineLimit(problem == nil ? 1 : nil)
            }
            .lineLimit(1)
        }
        .padding(.leading, 9).padding(.trailing, remove == nil ? 9 : 8).padding(.vertical, 5)
    }
}

private struct ComingBar: View {
    let percent: Int

    var body: some View {
        GeometryReader { space in
            Color(WindowLook.chosenItem).frame(width: space.size.width * CGFloat(percent) / 100)
        }
        .frame(height: 3).background(Color(WindowLook.chip))
        .accessibilityHidden(true)
    }
}

/// How far a file is on its way here. Only its card draws again.
private struct Coming<Content: View>: View {
    @ObservedObject var fetcher: ChatFileFetcher
    let id: String
    @ViewBuilder let content: (ChatFileFetcher.Shown?) -> Content

    var body: some View { content(fetcher.shown.flatMap { $0.id == id ? $0 : nil }) }
}

/// The files of a message. A picture that is on this Mac shows as one, and a sent canvas opens the chat's.
struct ChatFileRow: View {
    let files: [ChatFileItem]
    let host: String
    @Environment(\.chatCanvas) private var canvas
    @Environment(\.chatFiles) private var box

    var body: some View {
        FlowLayout(spacing: 6, fromBottom: true) {
            ForEach(files) { file in
                if let canvas, file.name == ChatCanvas.picture {
                    SentCanvas(canvas: canvas) { shown(file, help: $0) }
                } else if let box {
                    Coming(fetcher: box.sender.fetcher, id: file.id) { coming in shown(file, coming) { box.open(file) } }
                } else { shown(file) }
            }
        }
        .textSelection(.disabled)
    }

    @ViewBuilder
    private func shown(_ file: ChatFileItem, _ coming: ChatFileFetcher.Shown? = nil, help: String? = nil, open: (() -> Void)? = nil) -> some View {
        let problem = file.problem(coming?.failure, host: host)
        if let image = ChatPictures.image(file) {
            let picture = Image(nsImage: image).resizable().scaledToFill()
                .frame(width: 190, height: 118)
                .overlay(alignment: .bottom) { over(coming?.percent, problem) }
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .help(help ?? file.name)
            if let open {
                Button(action: open) { picture.contentShape(Rectangle()) }.buttonStyle(.plain)
                    .accessibilityLabel(file.action(coming?.percent)).accessibilityValue(problem ?? "")
            } else { picture.accessibilityLabel(file.name) }
        } else {
            ChatFileCard(file: file, percent: coming?.percent, problem: problem, help: help, open: open)
        }
    }

    /// What a card would say, on the picture.
    @ViewBuilder
    private func over(_ percent: Int?, _ problem: String?) -> some View {
        if let text = percent.map(ChatFileItem.coming) ?? problem.map({ Text($0) }) {
            VStack(spacing: 0) {
                text.font(.system(size: 11)).foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.65))
                percent.map(ComingBar.init)
            }
        }
    }
}

/// The chat has one canvas, on the device it was sent from.
private struct SentCanvas<Content: View>: View {
    @ObservedObject var canvas: OpenCanvas
    @ViewBuilder let content: (_ help: String) -> Content

    var body: some View {
        if canvas.canvas.things.isEmpty {
            content("This canvas was cleared, or is on another device.")
        } else {
            Button(action: canvas.open) { content("Open the canvas").contentShape(Rectangle()) }.buttonStyle(.plain)
        }
    }
}

extension EnvironmentValues {
    /// Of the chat around it.
    var chatCanvas: OpenCanvas? {
        get { self[ChatCanvasKey.self] }
        set { self[ChatCanvasKey.self] = newValue }
    }
    private struct ChatCanvasKey: EnvironmentKey { static let defaultValue: OpenCanvas? = nil }

    /// Opens the files of the chat around it, and says why one can't be.
    var chatFiles: ChatFileBox? {
        get { self[ChatFilesKey.self] }
        set { self[ChatFilesKey.self] = newValue }
    }
    private struct ChatFilesKey: EnvironmentKey { static let defaultValue: ChatFileBox? = nil }
}

// MARK: - The message box

/// The files above the message box, and why others aren't there.
struct ChatFileTray: View {
    @ObservedObject var box: ChatFileBox

    var body: some View {
        if !box.drafts.isEmpty || box.reading > 0 {
            FlowLayout(spacing: 6) {
                ForEach(box.drafts.withoutCanvasList(\.name)) { file in
                    ChatFileCard(file: ChatFileItem(file), open: { box.open(ChatFileItem(file)) }, remove: { box.remove(file.id) })
                }
                if box.reading > 0 { ProgressView().controlSize(.small).padding(10).accessibilityLabel("Reading the files") }
            }
        }
        ForEach(box.notes, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(.secondary) }
    }
}

struct ChatFileMenu: View {
    let box: ChatFileBox
    let openCanvas: () -> Void
    let window: () -> NSWindow?

    var body: some View {
        Menu {
            Button("Photos…", systemImage: "photo") { box.choosePhotos(in: window()) }
            Button("Files…", systemImage: "doc.text") { box.chooseFiles(in: window()) }
            Button("Canvas…", systemImage: "scribble", action: openCanvas)
        } label: {
            Image(systemName: "paperclip").font(.system(size: 15)).foregroundStyle(.secondary)
        }
        .labelStyle(.titleAndIcon)
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 24, height: 24)
        .help("Add photos or files").accessibilityLabel("Add photos or files")
    }
}

/// Takes files dragged onto any part of the page.
struct ChatDropArea: View {
    let box: ChatFileBox
    let isOn: Bool
    @State private var isTargeted = false

    var body: some View {
        ZStack {
            if isTargeted {
                RoundedRectangle(cornerRadius: 10).fill(Color(WindowLook.page).opacity(0.86))
                    .strokeBorder(Color(WindowLook.chosenItem), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .overlay { Text("Drop files to add them").font(.system(size: 17, weight: .semibold)) }
                    .padding(8)
                    .allowsHitTesting(false)
            }
            DropTarget(box: box, isOn: isOn, isTargeted: $isTargeted)
        }
    }

    private struct DropTarget: NSViewRepresentable {
        let box: ChatFileBox
        let isOn: Bool
        @Binding var isTargeted: Bool

        func makeNSView(context: Context) -> ChatDropView { ChatDropView() }

        func updateNSView(_ view: ChatDropView, context: Context) {
            view.isOn = isOn
            view.add = { [box] in box.add($0) }
            view.targeted = { isTargeted = $0 }
        }
    }
}

final class ChatDropView: NSView {
    var isOn = false
    var add: ([ChatFileSource]) -> Void = { _ in }
    var targeted: (Bool) -> Void = { _ in }

    init() {
        super.init(frame: .zero)
        registerForDraggedTypes(ChatFileSource.draggedTypes)
    }

    required init?(coder: NSCoder) { nil }

    /// Clicks are for the page below it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ drag: NSDraggingInfo) -> NSDragOperation {
        guard isOn, ChatFileSource.isOn(drag.draggingPasteboard, dragged: true) else { return [] }
        targeted(true)
        return .copy
    }

    override func draggingExited(_ drag: NSDraggingInfo?) { targeted(false) }
    override func draggingEnded(_ drag: NSDraggingInfo) { targeted(false) }

    override func performDragOperation(_ drag: NSDraggingInfo) -> Bool {
        targeted(false)
        let files = isOn ? ChatFileSource.read(drag.draggingPasteboard, dragged: true) : []
        add(files)
        return !files.isEmpty
    }
}

// MARK: - On the way

extension AgentChatStatus.Waiting {
    /// Why messages wait: "Waits on Genie: an Atem task is running".
    func why(agent: String) -> String {
        switch reason {
        case "task": return "an Atem task is running"
        case "typing": return "text is typed in the terminal"
        case "approval": return "an approval comes first"
        case "question": return "a question in the terminal comes first"
        case "menu": return "\(agent) has a menu open"
        default: return "\(agent) isn’t ready yet"
        }
    }
}

extension AtemSessionClient.Anyway {
    /// What the owner has to know of the text typed in the terminal.
    func note(provider: String) -> String? {
        switch self {
        case .done: return nil
        case .notPossible: return "The text in the terminal couldn’t be set aside, so your message still waits."
        case .setAside:
            let key = ["claude": "Ctrl+S", "codex": "↑"][provider]
            return "The text typed in the terminal is set aside." + (key.map { " Press \($0) there to bring it back." } ?? "")
        }
    }
}

/// The messages that the chat doesn't show yet: those that wait on the host, whichever device sent them, then this Mac's
/// own on their way. It watches the sender by itself, and the progress of a file
/// reaches only its line: neither draws or lays out the whole chat again.
struct WaitingMessages: View {
    @ObservedObject private var sender: ChatFileSender
    private let box: ChatFileBox
    private let client: AtemSessionClient?
    private let target: AtemSessionTarget
    private let host: String
    private let narrow: Bool
    /// The requests whose messages the chat shows, nil when it shows none.
    private let shown: Set<String>?
    private let isAway: Bool
    /// The owner may control the host's agents.
    private let controls: Bool
    private let isSendingAnyway: Bool
    /// What waits on the host, and why.
    private let kept: [AgentChatKept]
    private let waiting: AgentChatStatus.Waiting?
    private let openTerminal: () -> Void

    init(_ box: ChatFileBox, client: AtemSessionClient?, target: AtemSessionTarget, host: String, narrow: Bool = false, shown: Set<String>? = [],
         snapshot: AtemSessionChat.Snapshot? = nil, openTerminal: @escaping () -> Void = {}) {
        (self.box, sender, self.client, self.target, self.host, self.narrow, self.shown) = (box, box.sender, client, target, host, narrow, shown)
        isAway = client?.hasRegistrySnapshot != true
        (controls, isSendingAnyway) = (client?.canReviewApprovals == true, client?.isSendingAnyway(target) == true)
        (kept, waiting, self.openTerminal) = (snapshot?.waiting ?? [], snapshot?.status?.waiting, openTerminal)
    }

    private func keptRows(_ own: [ChatFileSender.Message], agent: String) -> [WaitingRow] {
        let kept = kept.filter { $0.text != nil && shown?.contains($0.requestId) != true }
        return kept.map { message in
            let here = own.first { $0.requestID == message.requestId }
            var row = WaitingRow(id: here?.id ?? message.requestId, text: message.text ?? "", discussed: false,
                files: message.files.withoutCanvasList(\.name).map { ChatFileItem($0) }, state: .sent, canCancel: controls && here?.isAskedBack != true, time: nil)
            row.request = message.requestId
            row.why = waiting?.why(agent: agent)
            // It sends all that wait, so it stands under the last.
            if message.requestId == kept.last?.requestId {
                row.offersTerminal = waiting?.reason == "typing"
                row.offersAnyway = controls && waiting?.anyway == true && !isSendingAnyway
            }
            return row
        }
    }

    var body: some View {
        let agent = client?.registry[target.session_id].map { AgentAuthText.provider($0.provider) } ?? "The agent"
        let own = sender.messages(for: target), waiting = keptRows(own, agent: agent), onHost = Set(waiting.map(\.request))
        let rows = waiting + own.filter {
            if case .back = $0.state { return false }
            return !$0.isAnothers && shown?.contains($0.requestID) != true && !onHost.contains($0.requestID)
        }.map { message in
            let time = message.state != .sent ? nil
                : client?.journal.snapshot.requests.first { $0.requestId == message.requestID }?.receipt?.updated_at
            return WaitingRow(id: message.id, text: message.text, discussed: message.discussed,
                files: message.files.withoutCanvasList(\.name).map { ChatFileItem($0) }, state: message.state, canCancel: message.canCancel, time: time.map { Date(timeIntervalSince1970: Double($0) / 1000) }, request: message.isKept ? message.requestID : nil)
        }
        WaitingRows(rows: rows, host: host, agent: agent, narrow: narrow, isAway: isAway, isEmpty: shown == nil, box: box, client: client,
            target: target, openTerminal: openTerminal).equatable()
    }
}

/// A waiting message without its progress.
private struct WaitingRow: Identifiable, Equatable {
    let id: String
    let text: String
    let discussed: Bool
    let files: [ChatFileItem]
    let state: ChatFileSender.Message.State
    let canCancel: Bool
    /// When the host took it.
    let time: Date?
    /// Its request, while it waits on the host.
    var request: String?
    var why: String?
    var offersTerminal = false
    var offersAnyway = false
}

private struct WaitingRows: View, Equatable {
    let rows: [WaitingRow]
    let host: String
    let agent: String
    let narrow: Bool
    let isAway: Bool
    /// The chat has no messages.
    let isEmpty: Bool
    let box: ChatFileBox
    let client: AtemSessionClient?
    let target: AtemSessionTarget
    let openTerminal: () -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.rows == b.rows && a.host == b.host && a.agent == b.agent && a.narrow == b.narrow && a.isAway == b.isAway && a.isEmpty == b.isEmpty
            && a.box === b.box && a.client === b.client && a.target == b.target
    }

    var body: some View {
        if rows.isEmpty, isEmpty { Text("No messages yet.").foregroundStyle(.secondary) }
        ForEach(rows) { row in
            VStack(alignment: .trailing, spacing: 4) {
                VStack(alignment: .leading, spacing: 8) {
                    if row.text.contains(where: { !$0.isWhitespace }) {
                        Text(AgentChatWire.isShell(row.text) ? AttributedString(row.text) : ChatText.styled(row.text))
                    }
                    if !row.files.isEmpty { ChatFileRow(files: row.files, host: host) }
                }
                .bubble(own: true)
                state(of: row).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.leading, narrow ? 40 : 90)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func state(of row: WaitingRow) -> some View {
        switch row.state {
        case .sending where row.files.isEmpty:
            line(isAway ? "Waiting for \(host)" : "Sending to \(host)", row, row.canCancel ? [.cancel] : [])
        case .sending:
            Capsule().fill(Color(WindowLook.chip)).frame(width: 190, height: 3)
                .overlay(alignment: .leading) {
                    ProgressPart(sender: box.sender, id: row.id) { Capsule().fill(Color(WindowLook.chosenItem)).frame(width: 190 * $0) }
                }
                .padding(.top, 2)
                .accessibilityHidden(true)
            let choices: [Choice] = row.canCancel ? [.cancel] : []
            if isAway {
                line("Waiting for \(host)", row, choices)
            } else {
                // Its longest text keeps the place.
                line("Sending to \(host) · 100%", row, choices).hidden().overlay(alignment: .trailing) {
                    ProgressPart(sender: box.sender, id: row.id) { line("Sending to \(host) · \(Int($0 * 100))%", row, choices) }
                }
            }
        case .sent where row.request != nil:
            line("Waits on \(host)" + (row.why.map { ": " + $0 } ?? ""), row,
                (row.offersAnyway ? [.anyway] : []) + (row.offersTerminal ? [.terminal] : []) + (row.canCancel ? [.cancel] : []))
        case .queued:
            Text("Sent. The agent reads it at its next step.")
        case .sent:
            Text((row.discussed ? ChatFileItem.discussed : ChatFileItem.place(row.files, host: host) ?? "Sent") + (row.time.map { " · " + ActivityListView.when($0) } ?? ""))
        case .held:
            line("Another device controls this agent.", row, [.takeOver, .cancel])
        case .menu:
            line("\(agent) has a menu open, so this wasn’t sent.", row, [.closeMenu, .cancel])
        case .failed(let reason):
            line(reason, row, row.canCancel ? [.again, .cancel] : [.again]).foregroundStyle(.red)
        case .back: EmptyView()
        }
    }

    private enum Choice: String {
        case again = "Try Again", takeOver = "Take Over and Send", closeMenu = "Close Menu and Send", anyway = "Send Anyway", terminal = "Open Terminal",
             cancel = "Cancel"
    }

    private func line(_ text: String, _ row: WaitingRow, _ choices: [Choice]) -> some View {
        let buttons = HStack(spacing: 0) {
            ForEach(choices, id: \.self) { choice in
                if choice != choices.first { Text(" · ") }
                Button { choose(choice, row) } label: { Text(choice.rawValue).underline() }.buttonStyle(.plain)
            }
        }
        .foregroundStyle(Color.secondary).fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { Text(text + (choices.isEmpty ? "" : " · ")).monospacedDigit().fixedSize(); buttons }
            VStack(alignment: .trailing, spacing: 2) { Text(text).multilineTextAlignment(.trailing); buttons }
        }
    }

    private func choose(_ choice: Choice, _ row: WaitingRow) {
        switch choice {
        case .again, .closeMenu: box.sender.retry(row.id, through: client)
        case .takeOver: box.sender.retry(row.id, takeover: true, through: client)
        case .terminal: openTerminal()
        case .anyway: box.sendAnyway(to: target, through: client)
        case .cancel:
            if let request = row.request { box.sender.askBack(request, through: client) } else { box.cancel(row.id, through: client) }
        }
    }
}

/// Shows how much of a message's files the host has, from 0 to 1.
private struct ProgressPart<Content: View>: View {
    @ObservedObject var sender: ChatFileSender
    let id: String
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        content(sender.messages.first { $0.id == id }.map { Double($0.received) / Double(max($0.total, 1)) } ?? 1)
    }
}

/// Lays views out in rows, wrapping at the width it is given.
struct FlowLayout: Layout {
    var spacing: CGFloat
    /// Lower ones stand at the bottom of their row.
    var fromBottom = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, place(subviews, width: bounds.width).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(size(subview, width: bounds.width)))
        }
    }

    /// One wider than a row gets the row, where its text is cut short.
    private func size(_ subview: LayoutSubview, width: CGFloat) -> CGSize {
        let size = subview.sizeThatFits(.unspecified)
        return size.width > width ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) : size
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], heights: [CGFloat] = [], row = 0
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        func endRow() {
            if fromBottom { for index in row..<origins.count { origins[index].y += rowHeight - heights[index] } }
            row = origins.count
        }
        for subview in subviews {
            let size = size(subview, width: width)
            if x > 0, x + size.width > width {
                endRow()
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            heights.append(size.height)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        endRow()
        return (origins, CGSize(width: widest, height: y + rowHeight))
    }
}
