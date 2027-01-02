import AstationRemote
import SwiftUI

/// The Tasks tab's field. The Station's AI checks a task before the host gets it.
@MainActor
final class TaskBox: ObservableObject {
    enum Step { case writing, checking, sending }
    /// How long the agent has for a task, in hours. Atem takes at most a day.
    nonisolated static let deadlines = [1, 4, 24]

    @Published var text = "" {
        didSet {
            guard text != oldValue else { return }
            (found, note) = (nil, nil)
            changed(text)
        }
    }
    @Published private(set) var step = Step.writing
    /// What the check asks about the text. Nothing was sent.
    @Published private(set) var found: RemoteTaskCheck?
    /// Why the last task wasn't sent.
    @Published private(set) var failure: String?
    /// The last task went without the check.
    @Published private(set) var note: String?
    /// Another number gives the field the keyboard.
    @Published private(set) var focus = 0
    @Published private var chosen: [String: Int] = [:]

    private let isOn: () -> Bool
    private let check: (String) async throws -> RemoteTaskCheck
    private let give: (String, Int) async throws -> Void
    private let changed: (String) -> Void
    private let limit: Duration
    /// The agent whose tasks these are.
    private var agent = ""
    /// Each agent's task that is on its way to the host.
    private var sending: [String: String] = [:]
    /// A text of the AI's own, which needs no check.
    private var suggested: String?
    private var run = UUID()

    init(isOn: @escaping () -> Bool, check: @escaping (String) async throws -> RemoteTaskCheck,
         give: @escaping (String, Int) async throws -> Void, changed: @escaping (String) -> Void = { _ in }, limit: Duration = .seconds(10)) {
        (self.isOn, self.check, self.give, self.changed, self.limit) = (isOn, check, give, changed, limit)
    }

    var hours: Int {
        get { chosen[agent] ?? Self.deadlines[0] }
        set { chosen[agent] = newValue }
    }

    var canSend: Bool { step == .writing && !Self.isBlank(text) }

    /// Another agent's tasks, or none's.
    func open(_ agent: String?) {
        (self.agent, suggested, run) = (agent ?? "", nil, UUID())
        step = sending[self.agent] == nil ? .writing : .sending
        (found, failure, note) = (nil, nil, nil)
    }

    /// Nothing goes once the field is out of sight.
    func leave() {
        guard step == .checking else { return }
        (run, step) = (UUID(), .writing)
    }

    func send(anyway: Bool = false) async {
        guard canSend else { return }
        let words = text, run = UUID()
        (self.run, found, failure, note) = (run, nil, nil, nil)
        var unchecked: String?
        if !anyway, words != suggested, isOn() {
            step = .checking
            let answer = await answer(words)
            guard self.run == run else { return }
            switch answer {
            case .success(let check)? where check.verdict != .pass:
                (found, step) = (check, .writing)
                return
            case .success?: break
            case .failure(let refusal as RemoteStationRefusal)? where refusal.code == "ai_not_set_up": break
            case .failure(let refusal as RemoteStationRefusal)? where refusal.code == "ai_daily_limit":
                unchecked = "Sent without the check. Today’s checks are used up."
            default: unchecked = "Sent without the check. The AI didn’t answer."
            }
        }
        let agent = agent
        (step, sending[agent]) = (.sending, words)
        let result: Result<Void, Error>
        do { result = .success(try await give(words, hours)) } catch { result = .failure(error) }
        sending[agent] = nil
        // Another agent's page may be open by now, or this one's again.
        guard self.agent == agent else { return }
        switch result {
        case .success:
            if text == words { text = "" }
            note = unchecked
        case .failure(let error): failure = error.localizedDescription
        }
        step = .writing
    }

    func use(_ words: String) {
        text = words
        suggested = words
        focus += 1
    }

    func edit() {
        found = nil
        focus += 1
    }

    /// Nil when there is none in time, whatever the request still waits for.
    private func answer(_ words: String) async -> Result<RemoteTaskCheck, Error>? {
        await withCheckedContinuation { reply in
            let first = First(reply), check = check, limit = limit
            let asking = Task { @MainActor in
                do { first.take(.success(try await check(words))) } catch { first.take(.failure(error)) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: limit)
                asking.cancel()
                first.take(nil)
            }
        }
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
}

@MainActor
private final class First<Value> {
    private var reply: CheckedContinuation<Value, Never>?
    init(_ reply: CheckedContinuation<Value, Never>) { self.reply = reply }

    func take(_ value: Value) {
        reply?.resume(returning: value)
        reply = nil
    }
}

struct TaskField: View {
    @ObservedObject var box: TaskBox
    let agent: String
    /// The agent's host is there.
    var isConnected = true
    let sendInChat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let found = box.found {
                TaskCheckCard(found: found, agent: agent, use: box.use, sendInChat: sendInChat, edit: box.edit) { Task { await box.send(anyway: true) } }
                    .padding(.bottom, 4)
            }
            HStack(alignment: .bottom, spacing: 8) {
                MessageBox(placeholder: "Give this agent a task", text: $box.text, send: send, focus: box.focus)
                    .disabled(box.step != .writing)
                    .accessibilityLabel("Task")
                Picker("Task deadline", selection: $box.hours) {
                    ForEach(TaskBox.deadlines, id: \.self) { Text("\($0) h deadline").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The agent has this long for the task. Then it stops and waits for your decision.")
                Button(box.step == .checking ? "Checking…" : "Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!box.canSend || !isConnected)
            }
            if let failure = box.failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            } else if let note = box.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private func send() {
        if isConnected { Task { await box.send() } }
    }
}

/// What the check asks, over the field.
private struct TaskCheckCard: View {
    let found: RemoteTaskCheck
    let agent: String
    let use: (String) -> Void
    let sendInChat: () -> Void
    let edit: () -> Void
    let sendAnyway: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(found.question ?? "\(agent) can answer it in the chat. A task is for work with a result.")
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            ForEach(found.texts, id: \.self) { text in
                Button { use(text) } label: {
                    Text(text).lineLimit(4).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11).padding(.vertical, 8)
                        .background(Color(WindowLook.page), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(WindowLook.line)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Puts this text in the field")
            }
            HStack(spacing: 8) {
                if found.verdict == .chat { Button("Send in Chat", action: sendInChat).buttonStyle(.borderedProminent) }
                Button("Edit My Text", action: edit)
                Button("Send Anyway", action: sendAnyway)
            }
        }
        .padding(EdgeInsets(top: 11, leading: 14, bottom: 13, trailing: 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(WindowLook.asks), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(WindowLook.line)))
    }

    private var title: String {
        switch found.verdict {
        case .goal: "What should be done?"
        case .result: "What should come back?"
        case .pass, .chat: "This looks like a chat message"
        }
    }
}
