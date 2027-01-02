import AstationRemote
import SwiftUI

/// The Tasks tab's field, or the text of a schedule in its form. The Station's AI checks a task before the host gets it.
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
    /// The form about repeating the task asked last, and shows what comes of it.
    @Published private(set) var isInForm = false
    /// Another number gives the field the keyboard, or the form's.
    @Published private(set) var focus = 0
    @Published private(set) var formFocus = 0
    @Published private var chosen: [String: Int] = [:]

    private let isOn: () -> Bool
    /// With the hours between two runs, for a schedule.
    private let check: (String, Int?) async throws -> RemoteTaskCheck
    private let give: (String, Int) async throws -> Void
    private let changed: (String) -> Void
    private let limit: Duration
    /// The agent whose tasks these are.
    private var agent = ""
    /// Each agent's task that is on its way to the host.
    private var sending: [String: String] = [:]
    /// A text of the AI's own, which needs no check for what it is meant.
    private var suggested: (text: String, inForm: Bool)?
    private var run = UUID()

    init(isOn: @escaping () -> Bool, check: @escaping (String, Int?) async throws -> RemoteTaskCheck,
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

    /// The form is gone, and what it showed with it. What the host gets already goes on.
    func leaveForm() {
        guard isInForm else { return }
        leave()
        (found, failure) = (nil, nil)
    }

    func send(anyway: Bool = false) async {
        await go(isChecked: anyway) { [give, hours] in try await give($0, hours) }
    }

    /// From the form. `every`: the hours between two runs. True once the host has it.
    func start(every: Int, isChecked: Bool, _ start: (String) async throws -> Void) async -> Bool {
        await go(inForm: true, every: every, isChecked: isChecked, start)
    }

    /// From the form: one task after all.
    func sendOnce(hours: Int) async -> Bool {
        await go(inForm: true, isChecked: true) { [give] in try await give($0, hours) }
    }

    @discardableResult
    private func go(inForm: Bool = false, every: Int? = nil, isChecked: Bool, _ give: (String) async throws -> Void) async -> Bool {
        guard canSend else { return false }
        let words = text, run = UUID()
        (self.run, isInForm, found, failure, note) = (run, inForm, nil, nil, nil)
        var unchecked: String?
        if !isChecked, suggested.map({ $0 == (words, inForm) }) != true, isOn() {
            step = .checking
            let answer = await answer(words, every: every)
            guard self.run == run else { return false }
            switch answer {
            case .success(let check)? where check.verdict != .pass:
                (found, step) = (check, .writing)
                return false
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
        do { result = .success(try await give(words)) } catch { result = .failure(error) }
        sending[agent] = nil
        // Another agent's page may be open by now, or this one's again.
        guard self.agent == agent else { return false }
        step = .writing
        switch result {
        case .success:
            if text == words { text = "" }
            note = unchecked
            return true
        case .failure(let error):
            failure = error.localizedDescription
            return false
        }
    }

    /// What a schedule's own text has to say, once its form is gone.
    func say(_ note: String) { self.note = note }

    func use(_ words: String) {
        text = words
        suggested = (words, isInForm)
        takeKeyboard()
    }

    func edit() {
        found = nil
        takeKeyboard()
    }

    private func takeKeyboard() { if isInForm { formFocus += 1 } else { focus += 1 } }

    /// Nil when there is none in time, whatever the request still waits for.
    private func answer(_ words: String, every: Int?) async -> Result<RemoteTaskCheck, Error>? {
        await withCheckedContinuation { reply in
            let first = First(reply), check = check, limit = limit
            let asking = Task { @MainActor in
                do { first.take(.success(try await check(words, every))) } catch { first.take(.failure(error)) }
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
    /// The form stands beside it, with what the check asked there.
    var hasForm = false
    /// Opens the form. Nil where the host has no schedules.
    var repeatTask: (() -> Void)?
    let sendInChat: () -> Void
    @State private var isNarrow = false

    private var saysIt: Bool { !(box.isInForm && hasForm) }

    var body: some View {
        // Beside a panel the field gets a line of its own.
        let row = isNarrow && repeatTask != nil ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 8)) : AnyLayout(HStackLayout(alignment: .bottom, spacing: 8))
        VStack(alignment: .leading, spacing: 6) {
            if let found = box.found, saysIt {
                TaskCheckCard(found: found, agent: agent, use: box.use, sendInChat: sendInChat, edit: box.edit) { Task { await box.send(anyway: true) } }
                    .padding(.bottom, 4)
            }
            row {
                MessageBox(placeholder: "Give this agent a task", text: $box.text, send: send, focus: box.focus)
                    .disabled(box.step != .writing)
                    .accessibilityLabel("Task")
                HStack(spacing: 8) {
                    Picker("Task deadline", selection: $box.hours) {
                        ForEach(TaskBox.deadlines, id: \.self) { Text("\($0) h deadline").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("The agent has this long for the task. Then it stops and waits for your decision.")
                    if let repeatTask {
                        Button("Repeat…", action: repeatTask)
                            .disabled(box.step != .writing || !isConnected)
                            .help("Gives the agent this task again and again")
                    }
                    Button(box.step == .checking && !box.isInForm ? "Checking…" : "Send", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!box.canSend || !isConnected)
                }
                .fixedSize()
            }
            if let failure = box.failure, saysIt {
                Text(failure).font(.caption).foregroundStyle(.red)
            } else if let note = box.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 400 } action: { isNarrow = $0 }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private func send() {
        if isConnected { Task { await box.send() } }
    }
}

/// What the check asks, over the field or the form's button.
struct TaskCheckCard: View {
    let found: RemoteTaskCheck
    let agent: String
    /// "Start Anyway" in the form.
    var anyway = "Send Anyway"
    /// For one that is done after its first run. Nil where nothing new starts.
    var sendOnce: (() -> Void)?
    let use: (String) -> Void
    /// Nil where no agent is open.
    let sendInChat: (() -> Void)?
    let edit: () -> Void
    let sendAnyway: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(found.question ?? (found.verdict == .once ? "What should each run do?"
                    : "\(agent) can answer it in the chat. A task is for work with a result."))
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { first; others }
                VStack(alignment: .leading, spacing: 8) { first; HStack(spacing: 8) { others } }
            }
        }
        .padding(EdgeInsets(top: 11, leading: 14, bottom: 13, trailing: 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(WindowLook.asks), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(WindowLook.line)))
    }

    @ViewBuilder private var first: some View {
        if found.verdict == .chat, let sendInChat { Button("Send in Chat", action: sendInChat).buttonStyle(.borderedProminent) }
        if found.verdict == .once, let sendOnce { Button("Send It Once", action: sendOnce).buttonStyle(.borderedProminent) }
    }

    @ViewBuilder private var others: some View {
        Button("Edit My Text", action: edit)
        Button(anyway, action: sendAnyway)
    }

    private var title: String {
        switch found.verdict {
        case .goal: "What should be done?"
        case .result: "What should come back?"
        case .once: "Done after the first run"
        case .pass, .chat: "This looks like a chat message"
        }
    }
}
