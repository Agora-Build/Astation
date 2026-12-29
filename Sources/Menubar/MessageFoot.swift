import SwiftUI

/// What stands under a message.
enum MessageFoot: Equatable {
    /// `none` while the agent still writes the message, `busy` while the AI writes a reply to another one.
    enum AI { case none, offered, busy, drafting }

    case empty
    case actions(ai: AI)
    case reader(paused: Bool, speed: String)
}

struct MessageFootView: View {
    let foot: MessageFoot
    /// No room for the names of Copy, Share and Listen.
    let narrow: Bool
    let spots: ChatSpots
    let message: String
    @State private var copied = false

    var body: some View {
        switch foot {
        case .empty: EmptyView()
        case .actions(let ai): NearSight { actions(ai) }
        case .reader(let paused, let speed): reader(paused, speed)
        }
    }

    private func actions(_ ai: MessageFoot.AI) -> some View {
        HStack(spacing: 15) {
            Button { copy() } label: { label(copied ? "checkmark" : ChatAction.copyMessage.symbol, copied ? "Copied" : "Copy") }
            Button { perform(.share) } label: { label(ChatAction.share.symbol, "Share") }
            Button { perform(.listen) } label: { label(ChatAction.listen.symbol, "Listen") }
            if ai == .drafting {
                HStack(spacing: 5) { ProgressView().controlSize(.mini); Text("Writing a reply…") }
            } else if ai != .none {
                words(.reply).disabled(ai == .busy)
            }
            if ai != .none { words(.explain) }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func label(_ symbol: String, _ name: String) -> some View {
        if narrow { Image(systemName: symbol).help(name).accessibilityLabel(name) }
        else { HStack(spacing: 5) { Image(systemName: symbol); Text(name) } }
    }

    private func words(_ action: ChatAction) -> some View {
        Button { perform(action) } label: {
            HStack(spacing: 5) { Image(systemName: action.symbol); Text(action.title(words: nil)) }
        }
    }

    private func perform(_ action: ChatAction) { spots.perform(action, ChatSpot(message: message), nil) }

    private func copy() {
        perform(.copyMessage)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }

    private func reader(_ paused: Bool, _ speed: String) -> some View {
        HStack(spacing: 10) {
            Button { spots.reader?.pauseOrContinue() } label: { Image(systemName: paused ? "play.fill" : "pause.fill").frame(width: 12) }
                .help(paused ? "Continue" : "Pause").accessibilityLabel(paused ? "Continue" : "Pause")
            Text("Reading aloud").fontWeight(.semibold)
            Button(speed) { spots.reader?.nextSpeed() }.help("Speed").accessibilityLabel("Speed \(speed)").foregroundStyle(.secondary)
            Button { spots.reader?.stop() } label: { Image(systemName: "xmark") }.help("Stop").accessibilityLabel("Stop")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .padding(.horizontal, 13).padding(.vertical, 5)
        .background(Color(WindowLook.chip), in: Capsule())
    }
}

/// Builds the buttons of the messages in sight and just beyond: under each of 500 they take a third of the time in
/// which the chat opens. The others keep the room for them.
private struct NearSight<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var isNear = false

    var body: some View {
        ZStack { if isNear { content.fixedSize() } }
            // In a narrow chat they run into the margin beside the message.
            .frame(minWidth: 0, alignment: .leading)
            .frame(height: 18)
            .onGeometryChange(for: Bool.self) { row in
                row.bounds(of: .scrollView)?.insetBy(dx: 0, dy: -300).intersects(CGRect(origin: .zero, size: row.size)) ?? true
            } action: { isNear = $0 }
    }
}
