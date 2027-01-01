import AppKit
import AstationRemote
import Combine
import SwiftUI

/// The session this Mac is in: people who talk, see a screen and draw. It is the user's own without an agent, or
/// somebody else's. One at a time.
@MainActor
final class OpenSession: ObservableObject {
    enum Page {
        /// The Portal is asked whether the account has one open.
        case looking
        case there(RemoteRoomHTTP.Open)
        case refused(String)
        /// `form` is filled in.
        case join
        case session(RemoteSession)
    }
    enum Stage { case faces, canvas, screen }

    struct Environment {
        /// Why none can start now.
        var refusal: () -> String?
        var portal: () throws -> RemoteRoomHTTP
        /// Without an account.
        var guestPortal: () throws -> RemoteRoomHTTP
        var voice: () -> RemoteSessionVoice & SessionPictures
        var wire: () -> CanvasWire
        var store: EarlierMessages
        var mac: TalkScreen.Mac
        var defaults: UserDefaults
    }

    struct Form: Equatable {
        static let longestName = 40
        var link = "", name = "", hasMicrophone = true
        /// Why it couldn't go in.
        var problem: String?

        /// The secret part of the link.
        var token: String? { RemoteSession.Door.token(in: link) }
        var shortName: String { String(String.UnicodeScalarView(name.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(Self.longestName))) }
    }

    /// What is asked before it ends.
    struct Question {
        let title: String
        let text: String
        /// The user's other device is in it too.
        let canLeave: Bool
    }
    enum Answer { case end, leave, stay }

    @Published private(set) var page: Page?
    @Published private(set) var stage = Stage.faces
    /// The card with the link is open.
    @Published private(set) var isInviting = false
    @Published var form = Form()
    /// Why a link did nothing.
    @Published private(set) var notice: String?
    let canvas: OpenCanvas
    let shared: SharedCanvas
    private(set) var screen: TalkScreen?
    private(set) var pictures: SessionPictures?

    /// Opens the window, or closes it.
    var showWindow: (Bool) -> Void = { _ in }
    var ask: (Question, @escaping (Answer) -> Void) -> Void = { $1(.end) }
    /// The screen the window is on, without the window.
    var wholeScreen: () -> TalkScreen.Place = { .display(CGMainDisplayID(), bar: nil) }

    private let environment: Environment
    private var looking: Task<Void, Never>?, forgetting: Task<Void, Never>?
    private static let nameKey = "AstationSessionName"
    private var watch: Set<AnyCancellable> = []

    init(_ environment: Environment) {
        self.environment = environment
        let canvas = OpenCanvas(store: environment.store)
        self.canvas = canvas
        shared = SharedCanvas(canvas: { chat in
            canvas.show(chat)
            return canvas
        }, wire: environment.wire)
        form.name = environment.defaults.string(forKey: Self.nameKey) ?? NSFullUserName()
        canvas.changed = { [shared, unowned canvas] maker in MainActor.assumeIsolated { shared.changed(canvas, by: maker) } }
    }

    private var running: RemoteSession? { if case .session(let session) = page, !session.isOver { session } else { nil } }
    var isRunning: Bool { running != nil }
    var isGuest: Bool { running?.isGuest == true }

    // MARK: - In

    /// "New Session". With one that runs, it comes to the front.
    func new() {
        showWindow(true)
        guard !isRunning else { return }
        look { [weak self] in self?.page = $0.voiceAI ? .refused(RemoteRoomError.inSession(RemoteRoomError.refused("room_open"))) : .there($0) }
    }

    private func look(_ there: @escaping (RemoteRoomHTTP.Open) -> Void) {
        ask { [weak self] portal in
            if let open = try await portal.open() { return { there(open) } }
            return { self?.makeNew(portal) }
        }
    }

    /// The open one, on this Mac too.
    func goIn(_ open: RemoteRoomHTTP.Open) { ask { [weak self] portal in { self?.start(.open(id: open.id), portal) } } }

    func endAndMakeNew(_ open: RemoteRoomHTTP.Open) {
        ask { [weak self] portal in
            try await portal.end(open.id)
            return { self?.makeNew(portal) }
        }
    }

    private func makeNew(_ portal: RemoteRoomHTTP) {
        start(.new, portal)
    }

    /// Asks the Portal, and goes on with what comes of it, unless the window was closed meanwhile.
    private func ask(_ work: @escaping (RemoteRoomHTTP) async throws -> () -> Void) {
        looking?.cancel()
        if let refusal = environment.refusal() { return page = .refused(refusal) }
        page = .looking
        looking = Task { [weak self, environment] in
            let next: () -> Void
            do { next = try await work(environment.portal()) } catch { next = { self?.page = .refused(RemoteRoomError.inSession(error)) } }
            if !Task.isCancelled { next() }
        }
    }

    /// "Join Session…", or a link to one was opened.
    func join(_ link: String? = nil) {
        showWindow(true)
        guard !isRunning else { return link == nil ? () : say("You’re in a session already. Leave it first, then open the link again.") }
        looking?.cancel()
        if let link { form.link = link }
        form.problem = nil
        page = .join
    }

    private func say(_ words: String) {
        notice = words
        forgetting?.cancel()
        forgetting = Task { [weak self] in if (try? await Task.sleep(for: .seconds(8))) != nil { self?.notice = nil } }
    }

    /// The form's button.
    func goIn() {
        guard let token = form.token, !form.shortName.isEmpty else { return }
        environment.defaults.set(form.shortName, forKey: Self.nameKey)
        form.problem = environment.refusal()
        guard form.problem == nil else { return }
        do { start(.link(token, name: form.shortName), try environment.guestPortal(), muted: !form.hasMicrophone) } catch { form.problem = RemoteRoomError.inSession(error) }
    }

    private func start(_ door: RemoteSession.Door, _ portal: RemoteRoomHTTP, muted: Bool = false) {
        let voice = environment.voice(), session = RemoteSession(portal: portal, voice: voice)
        let screen = TalkScreen(over: session.$state.map(\.isOver), pictures: voice, mac: environment.mac, wholeScreen: wholeScreen)
        (self.screen, pictures, stage, isInviting) = (screen, voice, .faces, false)
        canvas.show(nil)
        // As large as the window makes it, for one that starts before anybody opened it.
        if canvas.paperView == nil { canvas.room = SessionView.paper }
        shared.follow(session) { [unowned session] in Self.chat(session) }
        watch = [
            session.$state.sink { [weak self, unowned session] in if case .over(let why) = $0 { self?.ended(session, why) } },
            session.$screen.map { $0 != nil }.combineLatest(screen.$shared.map { $0 != nil }).map { $0 || $1 }.removeDuplicates().sink { [weak self] in
                self?.screen(isOn: $0)
            },
            // The owner of a discussion draws alone again.
            session.$live.removeDuplicates().sink { [weak self, unowned session] in if $0 == nil, session.state == .on { self?.loseCanvas() } }
        ]
        page = .session(session)
        session.start(door, muted: muted)
    }

    private static func chat(_ session: RemoteSession) -> EarlierMessages.ChatID { .init(host: "session", session: session.id) }

    // MARK: - Out

    /// End, or the window was closed.
    func end() {
        guard let session = running else { return leave() }
        // Without a guest it goes on.
        guard !session.isGuest, !session.others.isEmpty || !canvas.canvas.things.isEmpty else { return session.end() }
        ask(Question(title: session.others.isEmpty ? "End the session?" : "End the session for everybody?",
            text: canvas.canvas.things.isEmpty ? "" : "The canvas goes away with it. You can save it as a picture first.",
            canLeave: session.others.contains(where: \.isOwner))) { [weak session] answer in
            switch answer {
            case .end: session?.end()
            case .leave: session?.leave()
            case .stay: break
            }
        }
    }

    private func ended(_ session: RemoteSession, _ why: String) {
        canvas.finish()
        // One that lost its connection may go on, and this Mac comes back with its canvas.
        if !session.isGuest, !session.isLost, !session.id.isEmpty { environment.store.keep(ChatCanvas(), in: Self.chat(session)) }
        (isInviting, stage) = (false, .faces)
        // The user's own end needs no words.
        if why.isEmpty { leave() } else if session.isGuest, session.id.isEmpty {
            form.problem = why
            forget()
            page = .join
        }
    }

    private func leave() {
        looking?.cancel()
        forget()
        page = nil
        showWindow(false)
    }

    private func forget() { (watch, screen, pictures, notice) = ([], nil, nil, nil) }

    private func loseCanvas() {
        if stage == .canvas { stage = .faces }
        canvas.show(nil)
    }

    /// Before quit or sign-out: ends it while others can still be told.
    func finish(within limit: Duration) async {
        guard let session = running else { return leave() }
        await wait(limit) { await session.finish() }
    }

    // MARK: - The window

    /// Its button shows it, and pressed again the faces.
    func toggle(_ stage: Stage) {
        canvas.finish()
        canvas.panel = nil
        self.stage = self.stage == stage ? .faces : stage
    }

    private func screen(isOn: Bool) {
        guard isOn != (stage == .screen) else { return }
        canvas.finish()
        stage = isOn ? .screen : .faces
    }

    func chooseScreen() {
        isInviting = false
        Task { await screen?.choose() }
    }

    func invite() {
        screen?.closeList()
        isInviting.toggle()
        if isInviting { running?.addPeople() }
    }

    func closeCards() {
        screen?.closeList()
        isInviting = false
    }

    func turnLinkOff() {
        isInviting = false
        running?.turnLinkOff()
    }
}

extension RemoteSession.State {
    var isOver: Bool { if case .over = self { true } else { false } }
}

extension OpenSession.Environment {
    @MainActor static func real(_ hub: AstationHubManager) -> Self {
        .init(refusal: { [unowned hub] in hub.discussion?.isRunning == true ? "End your real-time discussion first." : TalkVoice.refusal(hub.rtcManager) },
            portal: { [unowned hub] in try hub.talkRooms() }, guestPortal: { [unowned hub] in try hub.sessionPortal() },
            voice: { [unowned hub] in TalkVoice(channel: hub.rtcManager, name: "session") }, wire: { SignalingWire() }, store: hub.earlierMessages, mac: .real,
            defaults: .standard)
    }
}

/// Its window. Closing it ends the session.
@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    private let open: OpenSession

    init(_ open: OpenSession) {
        self.open = open
        let window = NSWindow(contentViewController: NSHostingController(rootView: SessionView(open: open)))
        window.title = "Session"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = WindowLook.page
        window.setContentSize(SessionView.size)
        window.center()
        super.init(window: window)
        window.delegate = self
        open.showWindow = { [weak self] isOpen in isOpen ? self?.showAndFocus() : self?.close() }
        open.ask = { [weak self] in self?.ask($0, $1) }
        open.wholeScreen = { [weak window] in
            let screen = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return .display(screen?.uint32Value ?? CGMainDisplayID(), bar: (window?.windowNumber).flatMap(CGWindowID.init(exactly:)))
        }
    }

    required init?(coder: NSCoder) { nil }

    private func showAndFocus() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        open.end()
        return false
    }

    private func ask(_ question: OpenSession.Question, _ then: @escaping (OpenSession.Answer) -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (question.title, question.text)
        alert.addButton(withTitle: "End Session").hasDestructiveAction = true
        if question.canLeave { alert.addButton(withTitle: "Leave on This Mac Only") }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { answer in
            then(answer == .alertFirstButtonReturn ? .end : answer == .alertSecondButtonReturn && question.canLeave ? .leave : .stay)
        }
    }
}
