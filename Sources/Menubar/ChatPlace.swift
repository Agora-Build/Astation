import SwiftUI

/// Where one reads in the open chat. Whoever is at its newest message stays there. Whoever reads further up keeps what
/// they had, also when this Mac lets go of the chat's oldest messages, or has only the newest after a reconnect.
final class ChatPlace: ObservableObject {
    /// So close to the newest message still counts as there.
    private static let near: CGFloat = 48

    @Published private(set) var isAway = false
    /// What the button says on the way to the newest message. It stays there for a second click.
    @Published private var said: String?
    private var shown: [AgentChatWire] = []
    /// The newest message when one was last there.
    private var seen: String?
    /// What came doesn't join on to what is shown.
    private var isApart = false
    private var isMoving = false
    /// Scrolls to the newest message. Set by the chat.
    var toEnd: ((@escaping () -> Void) -> Void)?

    /// There is something to show while the chat's host is away.
    var hasMessages: Bool { !shown.isEmpty }

    /// What the chat shows of what it has now. Until it is loaded again, it shows what it had.
    func follow(_ now: [AgentChatWire], isLoaded: Bool = true) -> [AgentChatWire] {
        if !isLoaded, now.isEmpty, hasMessages { return shown }
        guard isAway, let first = shown.first?.messageId else { (isApart, shown) = (false, now); return now }
        // The chat loads anew.
        guard let next = now.first?.messageId else { return shown }
        if now.contains(where: { $0.messageId == first }) {
            (isApart, shown) = (false, now)
        } else if let joint = shown.firstIndex(where: { $0.messageId == next }) {
            (isApart, shown) = (false, shown[..<joint] + now)
        } else {
            isApart = true
        }
        return shown
    }

    /// The chat stands this far above its newest message.
    func stands(_ fromEnd: CGFloat) {
        guard !isMoving else { return }
        let isAway = fromEnd > Self.near
        if !isAway, isApart { return goToNewest() }
        if !isAway { seen = shown.last?.messageId }
        if self.isAway != isAway { self.isAway = isAway }
    }

    func goToNewest() {
        guard isAway, !isMoving, let toEnd else { return }
        (isMoving, said, isAway) = (true, news, false)
        toEnd { [weak self] in
            guard let self else { return }
            (isMoving, said, seen) = (false, nil, shown.last?.messageId)
        }
    }

    /// The chat is out of sight. It comes back at its newest message.
    func leave() { (isAway, said, seen, isApart, isMoving) = (false, nil, nil, false, false) }

    /// Another chat opens at its newest message.
    func reset() { leave(); shown = [] }

    /// What came while one reads further up.
    var news: String? {
        if let said { return said }
        guard isAway else { return nil }
        if isApart { return "New messages" }
        guard let last = shown.firstIndex(where: { $0.messageId == seen }) else { return nil }
        let count = shown[(last + 1)...].filter { $0.hasText || $0.files?.isEmpty == false }.count
        return count == 0 ? nil : count == 1 ? "1 new message" : "\(count) new messages"
    }
}

/// Over the end of a chat while one reads further up.
struct NewMessagesButton: View {
    let news: String?
    let goToNewest: () -> Void

    var body: some View {
        if let news {
            Button(action: goToNewest) {
                Label(news, systemImage: "arrow.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 13).padding(.vertical, 7).background(Color(WindowLook.chosenItem), in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
            .padding(.bottom, 12)
        }
    }
}
