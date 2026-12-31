import SwiftUI

/// The top of a panel beside the chat.
struct PanelHeader: View {
    let title: String
    let hint: String
    /// Its button makes it small, and doesn't close it.
    var shrinks = false
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(hint).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: shrinks ? "arrow.down.right.and.arrow.up.left" : "xmark").padding(5).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(shrinks ? "Make it small" : "Close").accessibilityLabel(shrinks ? "Make it small" : "Close")
        }
        .padding(EdgeInsets(top: 13, leading: 18, bottom: 10, trailing: 12))
    }
}

extension View {
    func sidePanel() -> some View {
        frame(width: ExplainPanel.width - 1)
            .padding(.leading, 1)
            .background(Color(WindowLook.page))
            .overlay(alignment: .leading) { Rectangle().fill(Color(WindowLook.line)).frame(width: 1) }
    }
}

/// What the owner said, in a panel.
struct OwnWords: View {
    let words: String

    init(_ words: String) { self.words = words }

    var body: some View {
        Text(words).textSelection(.enabled)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .foregroundStyle(.white)
            .background(Color(WindowLook.chosenItem), in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 38)
    }
}

/// "Explain with AI", beside the chat.
struct ExplainPanel: View {
    static let width: CGFloat = 352

    let help: ChatHelp
    let explanation: ChatHelp.Explanation
    @State private var question = ""
    private let latest = -1

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "Explain with AI", hint: "Only you see this. The agent doesn’t.", close: help.closeExplanation)
            line
            ScrollViewReader { scroll in
                ScrollView { talk.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 12) }
                    // An answer is read from its question on.
                    .onChange(of: explanation) { scroll.scrollTo(latest, anchor: .top) }
            }
            line
            HStack(alignment: .bottom, spacing: 8) {
                MessageBox(placeholder: "Ask about this message", text: $question, send: ask).accessibilityLabel("Ask about this message")
                Button("Ask", action: ask).buttonStyle(.borderedProminent).disabled(explanation.waiting || words.isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .sidePanel()
        // A question without an answer can be sent again.
        .onChange(of: explanation.problem) { if explanation.problem != nil, words.isEmpty { question = explanation.question ?? "" } }
    }

    private var words: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var line: some View { Rectangle().fill(Color(WindowLook.line)).frame(height: 1) }

    private var talk: some View {
        VStack(alignment: .leading, spacing: 11) {
            about
            if let answer = explanation.answer { text(answer) }
            ForEach(Array(explanation.asked.enumerated()), id: \.offset) { index, asked in
                OwnWords(asked.question).id(explanation.question == nil && index == explanation.asked.count - 1 ? latest : index)
                text(asked.answer)
            }
            if let question = explanation.question { OwnWords(question).id(latest) }
            if explanation.waiting { Text("Reading the message…").foregroundStyle(.secondary) }
            if let problem = explanation.problem { Text(problem).foregroundStyle(.secondary) }
            if explanation.offersReply {
                Button("Write my reply") {
                    if help.reply(to: explanation.message, before: explanation.before, asked: explanation.asked) { help.closeExplanation() }
                }
            }
        }
        .environment(\.openURL, OpenURLAction { ChatText.opens($0) ? .systemAction : .discarded })
    }

    /// The selected words, or how the message starts.
    private var about: some View {
        let start = String(ChatText.styled(explanation.words ?? String(explanation.message.text.prefix(300))).characters)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return Text(explanation.words == nil ? start : "“\(start)”")
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(Color(WindowLook.line)).frame(width: 3) }
    }

    private func text(_ answer: String) -> some View {
        Text(ChatText.styled(answer.replacingOccurrences(of: "(?m)^([ \\t]*)[-*] ", with: "$1•  ", options: .regularExpression)))
            .textSelection(.enabled)
    }

    private func ask() {
        guard !explanation.waiting, !words.isEmpty else { return }
        help.ask(words)
        question = ""
    }
}
