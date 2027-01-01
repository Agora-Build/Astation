import AppKit
import AstationRemote
import Combine
import ScreenCaptureKit

/// The connection of the owner's voice, which can carry one picture too.
@MainActor protocol TalkPictures: AnyObject {
    /// It came into a channel, and nothing is shared there yet.
    var joined: () -> Void { get set }
    /// `stopped`: it ended by itself.
    func share(_ place: TalkScreen.Place, stopped: @escaping () -> Void) async throws
    func stopSharing()
}

/// "Share your screen": a window or the whole screen, for the other people in the room. One at a time.
@MainActor
final class TalkScreen: ObservableObject {
    enum Place: Hashable {
        case window(CGWindowID)
        /// Without the small bar, or a session's own window.
        case display(CGDirectDisplayID, bar: CGWindowID?)
    }

    struct Source: Identifiable, Hashable {
        let id: Place
        let title: String
        let detail: String

        /// "The others see …"
        var seen: String { if case .window = id { "“\(title)”" } else { "your screen" } }
    }

    struct Window {
        let id: CGWindowID
        let title: String?
        let app: String?
        let isOwn: Bool
        let layer: Int
        let size: CGSize
    }

    /// What it asks this Mac.
    struct Mac {
        /// macOS lets Astation record the screen. Asks the owner if need be.
        var isAllowed: @MainActor () -> Bool
        var windows: @MainActor () async throws -> [Window]
        var isOpen: @MainActor (CGWindowID) -> Bool
    }

    /// The list to choose from, while it is open.
    @Published private(set) var list: [Source]?
    @Published private(set) var shared: Source?
    /// Why nothing is shared any more.
    @Published private(set) var trouble: String?

    private let pictures: TalkPictures, mac: Mac, wholeScreen: () -> Place
    private var watch: AnyCancellable?, clock: Task<Void, Never>?

    /// `over`: the discussion or session is.
    init(over: some Publisher<Bool, Never>, pictures: TalkPictures, mac: Mac, wholeScreen: @escaping () -> Place) {
        (self.pictures, self.mac, self.wholeScreen) = (pictures, mac, wholeScreen)
        pictures.joined = { [weak self] in self?.start() }
        watch = over.sink { [weak self] in if $0 { self?.stop() } }
    }

    convenience init(talk: RemoteTalk, pictures: TalkPictures, mac: Mac, wholeScreen: @escaping () -> Place) {
        self.init(over: talk.$state.map { if case .over = $0 { true } else { false } }, pictures: pictures, mac: mac, wholeScreen: wholeScreen)
    }

    /// The button. A second click closes the list.
    func choose() async {
        guard shared == nil else { return }
        if list != nil { return closeList() }
        trouble = nil
        guard mac.isAllowed() else { return }
        do {
            let windows = try await mac.windows()
            if shared == nil { list = Self.sources(windows, wholeScreen: wholeScreen()) }
        } catch { trouble = "Astation couldn’t list your windows. Try again." }
    }

    func closeList() { list = nil }

    func share(_ source: Source) {
        guard shared == nil else { return }
        (list, trouble, shared) = (nil, nil, source)
        start()
        guard case .window(let id) = source.id else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.look(for: id)
            }
        }
    }

    func stop() {
        clock?.cancel()
        list = nil
        guard shared != nil else { return }
        shared = nil
        pictures.stopSharing()
    }

    /// Also in the room's next channel, where the picture has to start again.
    private func start() {
        guard let source = shared else { return }
        Task {
            guard shared == source else { return }
            do { try await pictures.share(source.id, stopped: { [weak self] in self?.ended(source) }) } catch {
                if shared == source { stop(); trouble = "Astation couldn’t share \(source.seen). Try again." }
            }
        }
    }

    /// Nobody tells when a window closes.
    func look(for window: CGWindowID) {
        if let shared, shared.id == .window(window), !mac.isOpen(window) { ended(shared) }
    }

    private func ended(_ source: Source) {
        guard shared == source else { return }
        stop()
        if case .window(let id) = source.id, !mac.isOpen(id) { trouble = "\(source.seen) was closed. The others don’t see it any more." }
        else { trouble = "The others don’t see \(source.seen) any more." }
    }

    /// Astation's own windows first, with the canvas among them.
    static func sources(_ windows: [Window], wholeScreen: Place) -> [Source] {
        let bar: CGWindowID? = if case .display(_, let bar) = wholeScreen { bar } else { nil }
        // Menus, the Dock and the small bar are on other layers. Many apps have a tiny window with a title.
        let real = windows.filter { $0.id != bar && $0.layer == 0 && $0.title?.isEmpty == false && $0.app != nil && min($0.size.width, $0.size.height) >= 60 }
        return (real.filter(\.isOwn) + real.filter { !$0.isOwn }).map { Source(id: .window($0.id), title: $0.title!, detail: "A window of \($0.app!)") }
            + [Source(id: wholeScreen, title: "Whole screen", detail: "Also shows notifications")]
    }
}

extension TalkScreen.Mac {
    static let real = Self(
        isAllowed: { RTCManager.mayCaptureScreen() },
        windows: {
            try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows.map {
                .init(id: $0.windowID, title: $0.title, app: $0.owningApplication?.applicationName,
                    isOwn: $0.owningApplication?.processID == getpid(), layer: $0.windowLayer, size: $0.frame.size)
            }
        },
        isOpen: { id in
            // A closed window of Astation's stays in macOS's list.
            if let own = NSApp.windows.first(where: { $0.windowNumber == Int(id) }) { return own.isVisible || own.isMiniaturized || NSApp.isHidden }
            // Also in the Dock or on another desktop, unlike CGWindowListCopyWindowInfo with this one window.
            var number = UnsafeRawPointer(bitPattern: UInt(id))
            return CFArrayCreate(nil, &number, 1, nil).flatMap { CGWindowListCreateDescriptionFromArray($0) as? [Any] }?.isEmpty == false
        })
}
