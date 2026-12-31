import SwiftUI

/// What is chosen and typed on a card that is still open.
struct AskDraft: Equatable {
    struct Answer: Equatable {
        var options: Set<Int> = []
        /// Not nil while the box for one's own words is open.
        var words: String?
    }

    var answers: [Answer]
    /// Not nil while the box for what a plan should change is open.
    var change: String?

    init(_ questions: [AtemQuestion]?) { answers = Array(repeating: Answer(), count: questions?.count ?? 0) }

    mutating func choose(_ option: Int, of index: Int, several: Bool) {
        if several { answers[index].options.formSymmetricDifference([option]) } else { answers[index] = Answer(options: [option]) }
    }

    mutating func toggleWords(of index: Int, several: Bool) {
        guard answers[index].words == nil else { answers[index].words = nil; return }
        if !several { answers[index].options = [] }
        answers[index].words = ""
    }

    /// Nil until every question has an answer that can be sent.
    func answers(to questions: [AtemQuestion]) -> [AtemAnswer]? {
        let found = answers.map { answer in
            let words = Self.sent(answer.words)
            return AtemAnswer(options: answer.options.sorted(), text: words.isEmpty ? nil : words)
        }
        return AtemAnswer.fit(found, questions) ? found : nil
    }

    /// Nil while there is nothing to send, or too much.
    var wish: String? {
        let words = Self.sent(change)
        return AtemApprovalRequest.text(words, minimum: 1, maximum: AtemApprovalAnswer.mostMessageBytes, newlines: true, tabs: true) ? words : nil
    }

    /// Pasted text can have other line ends, and control characters, which the host refuses.
    static func sent(_ words: String?) -> String {
        let text = (words ?? "").replacingOccurrences(of: "\r\n?", with: "\n", options: .regularExpression)
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The drafts of all open cards, by the card. In memory only, and never in a log.
final class AskDrafts: ObservableObject {
    @Published private var drafts: [String: AskDraft] = [:]

    subscript(_ entry: ApprovalInboxEntry) -> AskDraft {
        get { drafts[entry.id] ?? AskDraft(entry.request.questions) }
        set { drafts[entry.id] = newValue }
    }

    func keep(only open: Set<String>) {
        if drafts.keys.contains(where: { !open.contains($0) }) { drafts = drafts.filter { open.contains($0.key) } }
    }
}

enum AskText {
    static func symbol(isPlan: Bool) -> String { isPlan ? "lightbulb" : "questionmark.circle" }

    static func heading(_ agent: String, questions: Int?) -> String {
        guard let questions else { return agent + " has a plan" }
        return agent + " asks" + (questions < 2 ? "" : " \(["two", "three", "four"][min(questions, 4) - 2]) things")
    }

    /// The question, or the plan's first line without Markdown's signs.
    static func title(_ questions: [AtemQuestion]?, plan: String?) -> String {
        if let question = questions?.first { return question.question }
        let line = plan?.split(separator: "\n").first { !$0.allSatisfy(\.isWhitespace) } ?? ""
        return String(ChatText.styled(String(line.drop { $0 == "#" || $0.isWhitespace })).characters)
    }

    /// Why the host has no answer, though one was sent.
    static func refusal(_ record: AtemSessionRequestRecord, from agent: String) -> String? {
        if let receipt = record.receipt {
            return receipt.state == .rejected ? AtemApprovalAnswer.words(for: .init(code: "rejected", detail: receipt.detail), from: agent) : nil
        }
        return record.refusal.map { AtemApprovalAnswer.words(for: $0, from: agent) }
    }
}

extension ApprovalInboxEntry {
    /// "Claude asks", or "Claude has a plan".
    var heading: String { AskText.heading(provider.capitalized, questions: request.questions?.count) }
    var title: String { AskText.title(request.questions, plan: request.plan) }
}

/// Claude's questions or its plan, over the message box.
struct AskCard: View {
    let entry: ApprovalInboxEntry
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var drafts: AskDrafts
    /// Brings a part of the card into sight, by its ID.
    let reveal: (String) -> Void
    @State private var focus: [String: Int] = [:]
    /// The box that was just asked for. It takes the keyboard. One that is there again after a switch of agents doesn't.
    @State private var opening: String?

    var body: some View {
        let draft = drafts[entry]
        VStack(alignment: .leading, spacing: 0) {
            AskHeading(symbol: AskText.symbol(isPlan: entry.request.plan != nil), text: entry.heading)
            Group {
                if let questions = entry.request.questions {
                    ForEach(questions.indices, id: \.self) { ask(questions[$0], $0, draft.answers[$0]) }
                } else if let plan = entry.request.plan {
                    PlanView(markdown: plan).equatable().padding(.top, 9)
                    if let change = draft.change {
                        box("What should \(entry.provider.capitalized) change?", change, id: boxID(0)) { drafts[entry].change = $0 }.padding(.top, 8)
                    }
                }
            }
            .disabled(!entry.canAnswer)
            if !entry.canAnswer {
                Text(entry.status).font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            } else if let refusal = entry.refusal {
                Text(refusal).font(.caption).foregroundStyle(.red).padding(.top, 8)
            }
            buttons(draft).disabled(!entry.canAnswer).padding(.top, 10)
        }
        .padding(EdgeInsets(top: 12, leading: 14, bottom: 13, trailing: 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(WindowLook.asks), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(WindowLook.line)))
        .background(ApprovalAttendanceView(entry: entry))
    }

    @ViewBuilder
    private func ask(_ question: AtemQuestion, _ index: Int, _ answer: AskDraft.Answer) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if !question.header.isEmpty { Text(question.header).font(.system(size: 12)).foregroundStyle(.secondary) }
            Text(question.question).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
            if question.multi_select { Text("You can choose several.").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .padding(.top, 9).padding(.bottom, 7)
        VStack(spacing: 6) {
            ForEach(question.options.indices, id: \.self) { option in
                AskChoice(label: question.options[option].label, detail: question.options[option].description,
                    several: question.multi_select, chosen: answer.options.contains(option)) {
                    drafts[entry].choose(option, of: index, several: question.multi_select)
                }
            }
            if entry.client.canSendWords(to: entry.target.session_id) {
                AskChoice(label: "Something else…", detail: "", several: question.multi_select, chosen: answer.words != nil) {
                    drafts[entry].toggleWords(of: index, several: question.multi_select)
                    if drafts[entry].answers[index].words != nil { opening = boxID(index) }
                }
                if let words = answer.words {
                    box("Your own words", words, id: boxID(index)) { drafts[entry].answers[index].words = $0 }
                }
            }
        }
    }

    private func boxID(_ index: Int) -> String { entry.id + "\u{0}\(index)" }

    private func box(_ placeholder: String, _ text: String, id: String, change: @escaping (String) -> Void) -> some View {
        let bytes = AskDraft.sent(text).utf8.count
        return VStack(alignment: .trailing, spacing: 3) {
            MessageBox(placeholder: placeholder, text: Binding(get: { text }, set: change), send: send, focus: focus[id, default: 0], leastLines: 2)
                .accessibilityLabel(placeholder)
            if bytes > AtemAnswer.mostBytes {
                Text(AtemApprovalAnswer.tooLong).font(.caption).foregroundStyle(.red)
            } else if bytes > AtemAnswer.mostBytes * 3 / 4 {
                Text("\(bytes.formatted()) of \(AtemAnswer.mostBytes.formatted()) bytes").font(.caption).foregroundStyle(.secondary)
            }
        }
        .id(id)
        .onAppear {
            guard opening == id else { return }
            opening = nil
            focus[id, default: 0] += 1
            DispatchQueue.main.async { reveal(id) }
        }
    }

    @ViewBuilder
    private func buttons(_ draft: AskDraft) -> some View {
        HStack(spacing: 8) {
            if let questions = entry.request.questions {
                Button("Send", action: send).buttonStyle(.borderedProminent).disabled(draft.answers(to: questions) == nil)
                Button("Don’t Answer") { inbox.answer(entry, decision: .deny) }
            } else if draft.change != nil {
                Button("Send", action: send).buttonStyle(.borderedProminent).disabled(draft.wish == nil)
                Button("Cancel") { drafts[entry].change = nil }
            } else {
                Button("Go Ahead") { inbox.answer(entry, decision: .allowOnce) }.buttonStyle(.borderedProminent)
                Button("Change It…") {
                    drafts[entry].change = ""
                    opening = boxID(0)
                }
            }
        }
    }

    private func send() {
        let draft = drafts[entry]
        if let questions = entry.request.questions {
            if let answers = draft.answers(to: questions) { inbox.answer(entry, decision: .answer, answers: answers) }
        } else if let wish = draft.wish { inbox.answer(entry, decision: .deny, message: wish) }
    }
}

private struct AskHeading: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 13)).frame(width: 15, height: 15).accessibilityHidden(true)
            Text(text).font(.system(size: 12.5))
        }
        .foregroundStyle(.secondary)
    }
}

/// One choice of a question. Tab and Space reach it whatever the Mac's keyboard settings say.
private struct AskChoice: View {
    let label: String
    let detail: String
    let several: Bool
    let chosen: Bool
    let choose: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        HStack(alignment: .top, spacing: 10) {
            mark.padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(label).fontWeight(.medium)
                if !detail.isEmpty { Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(Color(WindowLook.page), in: shape)
        .overlay(shape.strokeBorder(Color(chosen ? WindowLook.chosenItem : WindowLook.line)))
        .contentShape(shape)
        .contentShape(.focusEffect, shape)
        .onTapGesture(perform: choose)
        .focusable(isEnabled)
        .onKeyPress(.space) { choose(); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.isEmpty ? label : label + ", " + detail)
        .accessibilityValue(chosen ? "Chosen" : "Not chosen")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose() }
    }

    private var mark: some View {
        let accent = Color(WindowLook.chosenItem), field = Color(WindowLook.page)
        return ZStack {
            if several {
                RoundedRectangle(cornerRadius: 4).fill(chosen ? accent : .clear)
                RoundedRectangle(cornerRadius: 4).strokeBorder(chosen ? accent : .secondary, lineWidth: 1.5)
                if chosen { Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(field) }
            } else {
                Circle().fill(chosen ? accent : .clear)
                Circle().strokeBorder(chosen ? accent : .secondary, lineWidth: 1.5)
                if chosen { Circle().fill(field).frame(width: 5, height: 5) }
            }
        }
        .frame(width: 16, height: 16)
    }
}

/// A plan as a message shows its text, folded to a few lines while it is longer.
private struct PlanView: View, Equatable {
    static let folded: CGFloat = 190
    let markdown: String
    @State private var height: CGFloat = 0
    @State private var showsAll = false

    static func == (a: Self, b: Self) -> Bool { a.markdown == b.markdown }

    var body: some View {
        let isLong = height > Self.folded, folds = isLong && !showsAll, page = Color(WindowLook.page)
        VStack(alignment: .leading, spacing: 6) {
            Text(ChatText.plan(markdown)).textSelection(.enabled).lineSpacing(3)
                .environment(\.openURL, OpenURLAction { ChatText.opens($0) ? .systemAction : .discarded })
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 13).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .frame(height: folds ? Self.folded : nil, alignment: .top)
                .overlay(alignment: .bottom) {
                    if folds { LinearGradient(colors: [page.opacity(0), page], startPoint: .top, endPoint: .bottom).frame(height: 44).allowsHitTesting(false) }
                }
                .background(page)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(WindowLook.line)))
            if isLong {
                Button(showsAll ? "Show less" : "Show all") { showsAll.toggle() }
                    .buttonStyle(.plain).foregroundStyle(Color(WindowLook.chosenItem))
            }
        }
    }
}

/// What became of a question or a plan, for every device alike.
struct AskOutcome: Equatable {
    struct Row: Equatable {
        let question: String
        var answer: String?
    }

    let symbol: String
    let heading: String
    let rows: [Row]

    /// Nil for any other part of a message.
    init?(_ part: AgentChatPart, agent: String) {
        guard part.kind == "approval", part.questions != nil || part.plan != nil else { return nil }
        let questions = (part.questions ?? []).map(\.question), title = AskText.title(part.questions, plan: part.plan)
        func all(_ answer: String? = nil) -> [Row] { (part.plan == nil ? questions : [title]).map { Row(question: $0, answer: answer) } }
        func given() -> [Row] {
            guard let answers = part.answers else { return all() }
            return zip(part.questions ?? [], answers).map { question, answer in
                let said = answer.options.map { question.options[$0].label } + [answer.text].compactMap { $0 }
                return Row(question: question.question, answer: said.isEmpty ? "No answer" : said.joined(separator: ", "))
            }
        }
        switch part.state {
        case "answered": (symbol, heading, rows) = ("checkmark", "You answered", given())
        case "allowed": (symbol, heading, rows) = ("checkmark", "You answered", all("Go ahead"))
        case "denied" where part.plan != nil:
            (symbol, heading, rows) = ("checkmark", "You answered", all("Change it" + (part.note.map { ": " + $0 } ?? "")))
        case "denied" where part.note?.isEmpty == false: (symbol, heading, rows) = ("checkmark", "You answered", all(part.note))
        case "denied": (symbol, heading, rows) = ("checkmark", "You didn’t answer", [Row(question: title, answer: "No answer")])
        case "answered_terminal": (symbol, heading, rows) = ("checkmark", "Answered in the terminal", given())
        case "expired": (symbol, heading, rows) = ("clock", "This request expired", all())
        case "pending":
            (symbol, heading) = (AskText.symbol(isPlan: part.plan != nil), AskText.heading(agent, questions: part.questions?.count))
            rows = all()
        default: (symbol, heading, rows) = ("xmark", "This request is closed", all())
        }
    }

    var text: String { rows.flatMap { [$0.question, $0.answer].compactMap { $0 } }.joined(separator: "\n") }
}

struct AskOutcomeView: View {
    let outcome: AskOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            AskHeading(symbol: outcome.symbol, text: outcome.heading)
            ForEach(Array(outcome.rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.question).foregroundStyle(row.answer == nil ? .primary : .secondary)
                    if let answer = row.answer { Text(answer).fontWeight(.medium) }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 13).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(WindowLook.line)))
    }
}

/// In a list: what is asked, and the way to its card in the chat.
struct AskRow: View {
    let entry: ApprovalInboxEntry
    @ObservedObject var inbox: ApprovalInbox
    let openChat: (ApprovalInboxEntry) -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(entry.provider.capitalized) on \(entry.host)").font(.headline)
                Text(entry.title).lineLimit(3).textSelection(.enabled)
                if !entry.canAnswer { Text(entry.status).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if entry.available, entry.resolution == nil {
                Button("Open Chat") { openChat(entry) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(16).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
        .background(ApprovalAttendanceView(entry: entry))
    }
}
