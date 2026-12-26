import SwiftUI

/// How many requests wait on a page, on its row in the Settings sidebar. Nothing while no agent asks.
struct AgentRequestCount: View {
    @ObservedObject var requests: AgentRequests
    let page: AgentRequests.Page

    var body: some View {
        let count = requests.count(on: page)
        if count > 0 {
            Text("\(count)").font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                // The selected row can have the accent color too.
                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                .help("Requests from agents").accessibilityLabel("\(count) requests from agents")
        }
    }
}

/// Agents' requests at the top of Connections or of Credentials. Nothing while no agent asks.
struct AgentRequestRows: View {
    @ObservedObject var requests: AgentRequests
    let page: AgentRequests.Page
    let projects: [AccountProject]
    /// Every paired host.
    let hosts: [ProjectHost]
    /// Opens Add Credential… for something an agent needs. nil while the page can't.
    var addCredential: ((AgentRequest) -> Void)?

    @State private var sheet: Sheet?

    private enum Sheet: Identifiable {
        case review(AgentRequest)
        case reply(AgentRequest)

        var id: String {
            switch self {
            case .review(let request): return "review \(request.id)"
            case .reply(let request): return "reply \(request.id)"
            }
        }
    }

    var body: some View {
        let open = requests.on(page)
        // An answer to a request that had ended takes its row away, so the rows stay, even empty, while an alert is up.
        if !open.isEmpty || requests.failure != nil || requests.notice != nil {
            VStack(spacing: 8) { ForEach(open, content: row) }
                .sheet(item: $sheet, content: sheetView)
                .alert("Couldn’t Send the Answer", isPresented: Binding(get: { requests.failure != nil },
                    set: { if !$0 { requests.failure = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(requests.failure ?? "") }
                .alert("Request Ended", isPresented: Binding(get: { requests.notice != nil },
                    set: { if !$0 { requests.notice = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(requests.notice ?? "") }
        }
    }

    private func row(_ request: AgentRequest) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(request.title(hosts: hosts)).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Text(request.quote).lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if request.kind == .need {
                    Button("Reply…") { sheet = .reply(request) }
                    Button("Add Credential…") { addCredential?(request) }.disabled(addCredential == nil)
                } else {
                    Button("Review…") { sheet = .review(request) }
                }
            }
            .controlSize(.small)
            .disabled(requests.busy)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .review(let request):
            AgentRequestSheet(review: AgentRequestReview(request, projects: projects, hosts: hosts)) { choice in
                send { await requests.answer(request, choice?.answer ?? .denied, reason: choice?.reason) }
            }
        case .reply(let request):
            AgentReplySheet(title: AgentReply.title(request, hosts: hosts), quote: request.quote) { text in
                send { await requests.reply(request, text) }
            }
        }
    }

    /// The sheet closes, and an approval waits for the owner's Touch ID.
    private func send(_ answer: @escaping () async -> Void) {
        sheet = nil
        Task { await answer() }
    }
}

/// "Let agents use NPM_TOKEN?": one scope to pick, then Approve with Touch ID, or Deny.
struct AgentRequestSheet: View {
    let review: AgentRequestReview
    /// The choice approved. nil denies.
    let answer: (AgentRequestReview.Choice?) -> Void
    @State private var picked: AgentRequest.Answer?
    @Environment(\.dismiss) private var dismiss

    init(review: AgentRequestReview, answer: @escaping (AgentRequestReview.Choice?) -> Void) {
        self.review = review
        self.answer = answer
        _picked = State(initialValue: review.initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.title).font(.title3.weight(.semibold))
            Text(lead).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(AgentRequestReview.label).font(.caption).foregroundStyle(.secondary)
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(review.choices.enumerated()), id: \.element.id) { index, choice in
                            if index > 0 { Divider() }
                            row(choice).padding(.vertical, 5).padding(.horizontal, 4)
                        }
                    }
                }
            }
            Text(review.hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Deny") { answer(nil) }
                Spacer()
                Button("Not Now") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Approve with Touch ID") { if let choice = review.choices.first(where: { $0.answer == picked }) { answer(choice) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// The text, with who asks in bold.
    private var lead: AttributedString {
        var who = AttributedString(review.who)
        who.inlinePresentationIntent = .stronglyEmphasized
        return who + AttributedString(review.text.dropFirst(review.who.count))
    }

    private func row(_ choice: AgentRequestReview.Choice) -> some View {
        let on = picked == choice.answer
        return Button { picked = choice.answer } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "circle.inset.filled" : "circle").foregroundStyle(on ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(choice.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// "Reply to Claude Code on Truck": a message to that agent's chat.
struct AgentReplySheet: View {
    let title: String
    /// What the agent wrote.
    let quote: String
    let send: (String) -> Void
    @State private var message = ""
    @State private var refusal: String?

    var body: some View {
        ProjectSheet(title: title, text: quote, refusal: refusal) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Message").font(.caption).foregroundStyle(.secondary)
                TextField(AgentReply.placeholder, text: $message, axis: .vertical).lineLimit(3, reservesSpace: true)
                Text(AgentReply.hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            Button("Send") {
                if let text = AgentReply.text(message) { send(text) } else { refusal = AgentReply.empty }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        // Keeps a long message from growing the sheet past the screen.
        .lineLimit(8)
    }
}
