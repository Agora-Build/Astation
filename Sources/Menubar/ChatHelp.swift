import AstationRemote
import SwiftUI

/// One message, as its menu, its buttons and the AI take it.
struct ChatWords: Equatable {
    let id: String
    let text: String
    /// The agent wrote it, so there is something to answer.
    var fromAgent = true
}

/// "Reply with AI" and "Explain with AI" on the open agent's messages, and the reader of "Listen".
final class ChatHelp: ObservableObject {
    struct Explanation: Equatable {
        let id = UUID()
        let message: ChatWords
        /// The selected part, when only that is explained.
        let words: String?
        let before: [RemoteAIAsk.Said]
        fileprivate(set) var answer: String?
        /// The owner's questions with their answers.
        fileprivate(set) var asked: [RemoteAIAsk.Asked] = []
        /// The question that has no answer yet.
        fileprivate(set) var question: String?
        fileprivate(set) var problem: String?
        fileprivate(set) var waiting = true

        var offersReply: Bool { message.fromAgent && !asked.isEmpty && !waiting }

        fileprivate func ask(_ question: String?) -> RemoteAIAsk {
            // "The second point" is one of the explanation's, so a question comes with that too.
            let first = answer.map { RemoteAIAsk.Asked(question: words == nil ? "Explain this message." : "Explain these words.", answer: $0) }
            let asked = question == nil ? [] : (first.map { [$0] } ?? []) + self.asked
            return RemoteAIAsk(.explain, message.text, language: ChatHelp.language, before: before.isEmpty ? nil : before,
                words: words, asked: asked.isEmpty ? nil : asked, question: question)
        }
    }

    /// What is typed under an explanation. Apart, so that typing draws only the panel anew.
    final class Question: ObservableObject {
        @Published var text = "" { didSet { if text != oldValue { keep(text) } } }
        /// Saves it for the open chat.
        var keep: (String) -> Void = { _ in }
        var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    let reader: MessageReader
    @Published private(set) var explanation: Explanation?
    let question = Question()
    /// The message the AI writes a reply to.
    @Published private(set) var drafting: String?
    /// Why it wrote none.
    @Published private(set) var note: String?
    private let prompt: Binding<String>
    private let askAI: @MainActor (RemoteAIAsk) async throws -> String
    private var draft: UUID?
    /// Something else may stand where the explanation opens.
    var willExplain: () -> Void = {}

    static var language: String { Locale.preferredLanguages.first ?? "en" }

    init(prompt: Binding<String>, reader: MessageReader = MessageReader(), askAI: @escaping @MainActor (RemoteAIAsk) async throws -> String) {
        (self.prompt, self.reader, self.askAI) = (prompt, reader, askAI)
    }

    /// Another agent, or none.
    func reset() {
        reader.stop()
        closeExplanation()
        (drafting, note, draft) = (nil, nil, nil)
    }

    func clearNote() { if note != nil { note = nil } }

    /// Puts a draft in the empty message box, unless the owner started to write. False when it can't begin.
    @discardableResult
    func reply(to message: ChatWords, before: [RemoteAIAsk.Said], asked: [RemoteAIAsk.Asked] = []) -> Bool {
        guard drafting == nil else { return false }
        guard boxIsEmpty else {
            note = "Empty the message box to use Reply with AI."
            return false
        }
        let id = UUID()
        (draft, drafting, note) = (id, message.id, nil)
        let ask = RemoteAIAsk(.reply, message.text, language: Self.language, before: before.isEmpty ? nil : before,
            asked: asked.isEmpty ? nil : asked)
        Task { @MainActor [weak self, askAI] in
            let (text, problem) = await Self.answer(askAI, ask)
            guard let self, draft == id else { return }
            (draft, drafting) = (nil, nil)
            guard let text else { note = problem; return }
            if boxIsEmpty { prompt.wrappedValue = text } else { note = "You started writing, so the AI’s reply wasn’t used." }
        }
        return true
    }

    func explain(_ message: ChatWords, words: String?, before: [RemoteAIAsk.Said]) {
        willExplain()
        explanation = Explanation(message: message, words: words, before: before)
        askNext(nil)
    }

    func ask(_ question: String) {
        guard var explanation, !explanation.waiting else { return }
        (explanation.question, explanation.problem, explanation.waiting) = (question, nil, true)
        self.explanation = explanation
        self.question.text = ""
        askNext(question)
    }

    func closeExplanation() {
        if explanation?.waiting == true { askAgain() }
        explanation = nil
    }

    /// A question without an answer is in the box again, unless the owner has typed another.
    private func askAgain() {
        if let asked = explanation?.question, question.words.isEmpty { question.text = asked }
    }

    private func askNext(_ question: String?) {
        guard let ask = explanation?.ask(question), let id = explanation?.id else { return }
        Task { @MainActor [weak self, askAI] in
            let (text, problem) = await Self.answer(askAI, ask)
            guard let self, var explanation, explanation.id == id else { return }
            explanation.waiting = false
            if let text {
                if let question { explanation.asked.append(.init(question: question, answer: text)); explanation.question = nil }
                else { explanation.answer = text }
            }
            explanation.problem = problem
            self.explanation = explanation
            if problem != nil { askAgain() }
        }
    }

    private var boxIsEmpty: Bool { prompt.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @MainActor static func answer(_ askAI: (RemoteAIAsk) async throws -> String, _ ask: RemoteAIAsk) async -> (text: String?, problem: String?) {
        do { return (try await askAI(ask), nil) } catch {
            let code = switch error {
            case let refusal as RemoteStationRefusal: refusal.code
            case RemoteRecoveryTransportError.authenticationRequired, AccountLoginError.signInRequired: "sign_in_required"
            default: ""
            }
            return (nil, problem(code))
        }
    }

    static func problem(_ code: String) -> String {
        switch code {
        case "ai_not_set_up": "AI isn’t set up on your Station yet."
        case "ai_daily_limit": "You’ve used today’s AI answers. Try again tomorrow."
        case "message_too_long": "This message is too long for the AI."
        case "ai_no_answer": "The AI had no answer for this message."
        case "sign_in_required": "Sign in to Agora.Build again."
        default: "The AI didn’t answer. Try again."
        }
    }

    /// The few messages just before `id` that hold words, oldest first. The Station takes 100,000 bytes in all.
    static func before(_ id: String, in messages: [ChatWords]) -> [RemoteAIAsk.Said] {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return [] }
        var room = 90_000 - messages[index].text.utf8.count, before: [RemoteAIAsk.Said] = []
        for message in messages[..<index].reversed() where !message.text.isEmpty {
            room -= message.text.utf8.count
            guard room >= 0, before.count < RemoteAIAsk.mostBefore else { break }
            before.insert(.init(message.fromAgent ? .agent : .person, message.text), at: 0)
        }
        return before
    }
}
