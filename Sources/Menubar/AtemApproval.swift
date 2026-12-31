import Foundation

struct AtemApprovalRule: Codable, Equatable {
    let rule_id: String
    let label: String
    let scope: String

    var valid: Bool {
        AtemSessionWire.opaque(rule_id) && AtemApprovalRequest.text(label, minimum: 1, maximum: 256)
            && AtemApprovalRequest.text(scope, minimum: 1, maximum: 256)
    }

    static func validSessionList(_ rules: [Self]) -> Bool {
        rules.count <= 32 && rules.allSatisfy { $0.valid && $0.scope == "session" }
            && Set(rules.map(\.rule_id)).count == rules.count
    }
}

/// One of Claude's questions, with the choices it offers.
struct AtemQuestion: Codable, Equatable {
    struct Option: Codable, Equatable {
        let label: String
        let description: String
    }
    static let mostOptions = 8
    let header: String
    let question: String
    let multi_select: Bool
    let options: [Option]

    var valid: Bool {
        AtemApprovalRequest.text(header, minimum: 0, maximum: 64)
            && AtemApprovalRequest.text(question, minimum: 1, maximum: 2048, newlines: true)
            && (1...Self.mostOptions).contains(options.count) && options.allSatisfy {
                AtemApprovalRequest.text($0.label, minimum: 1, maximum: 256)
                    && AtemApprovalRequest.text($0.description, minimum: 0, maximum: 1024, newlines: true)
            }
    }

    var contentBytes: Int {
        header.utf8.count + question.utf8.count
            + options.reduce(0) { $0 + $1.label.utf8.count + $1.description.utf8.count }
    }
}

/// The answer to one question: the numbers of the chosen options, and the person's own words.
struct AtemAnswer: Codable, Equatable {
    static let mostBytes = 2048
    var options: [Int] = []
    var text: String?

    var valid: Bool { isReadable && (!options.isEmpty || text != nil) }

    private var isReadable: Bool {
        options.allSatisfy { (0..<AtemQuestion.mostOptions).contains($0) } && zip(options, options.dropFirst()).allSatisfy { $0 < $1 }
            && text.map { AtemApprovalRequest.text($0, minimum: 1, maximum: Self.mostBytes, newlines: true, tabs: true) } != false
    }

    func fits(_ question: AtemQuestion) -> Bool {
        valid && options.allSatisfy(question.options.indices.contains)
            && (question.multi_select || options.count + (text == nil ? 0 : 1) == 1)
    }

    static func fit(_ answers: [Self], _ questions: [AtemQuestion]) -> Bool {
        answers.count == questions.count && zip(answers, questions).allSatisfy { $0.fits($1) }
    }

    /// Whether these can stand in the chat as given. The terminal also takes words beside one choice, and no answer.
    static func tell(_ answers: [Self], _ questions: [AtemQuestion]) -> Bool {
        answers.count == questions.count && zip(answers, questions).allSatisfy { $0.isReadable && $0.options.allSatisfy($1.options.indices.contains) }
    }
}

private extension AtemAnswer {
    init(_ json: AtemSessionJSON) throws {
        guard case .object(let fields) = json, Set(fields.keys).isSubset(of: ["options", "text"]),
              case .array(let numbers)? = fields["options"], fields["text"] == nil || fields["text"]?.string != nil else {
            throw AtemSessionJSON.Invalid.json
        }
        options = try numbers.map {
            guard case .integer(let number) = $0 else { throw AtemSessionJSON.Invalid.json }
            return Int(number)
        }
        text = fields["text"]?.string
        try AtemSessionWire.check(valid)
    }

    var json: AtemSessionJSON {
        var fields: AtemSessionJSON.Object = ["options": .array(options.map { .integer(Int64($0)) })]
        if let text { fields["text"] = .string(text) }
        return .object(fields)
    }
}

struct AtemApprovalRequest: Codable, Equatable {
    let approval_id: String
    let session_id: String
    let process_gen: String
    let tool: String
    let summary: String
    let created_at: UInt64
    let always_rules: [AtemApprovalRule]
    /// What Claude asks, or the plan it wants a yes for.
    var questions: [AtemQuestion]?
    var plan: String?

    /// Claude's own question or plan. Any other approval is about a tool it wants to use.
    var isAsk: Bool { questions != nil || plan != nil }

    var valid: Bool {
        AtemSessionWire.uuid(approval_id) && AtemSessionWire.session(session_id) && AtemSessionWire.uuid(process_gen)
            && Self.text(tool, minimum: 1, maximum: 128) && Self.text(summary, minimum: 0, maximum: 512)
            && created_at <= AtemSessionWire.maximumCounter && always_rules.count <= 8
            && always_rules.allSatisfy(\.valid) && Set(always_rules.map(\.rule_id)).count == always_rules.count
            && Self.validAsk(questions, plan, rules: always_rules)
    }

    /// Questions or a plan, never both, and no rule to save with either.
    static func validAsk(_ questions: [AtemQuestion]?, _ plan: String?, rules: [AtemApprovalRule]?) -> Bool {
        if questions == nil, plan == nil { return true }
        return (questions == nil) != (plan == nil) && rules?.isEmpty == true
            && questions.map { (1...4).contains($0.count) && $0.allSatisfy(\.valid) } != false
            && plan.map { text($0, minimum: 1, maximum: 32_768, newlines: true, tabs: true) } != false
    }

    static func text(_ value: String, minimum: Int, maximum: Int, newlines: Bool = false, tabs: Bool = false) -> Bool {
        (minimum...maximum).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
            (newlines && $0.value == 10) || (tabs && $0.value == 9) || ($0.value >= 32 && !(127...159).contains($0.value))
        }
    }

    static let closeReasons = ["answered_remote", "answered_terminal", "interrupted", "timed_out", "released", "process_ended"]
}

struct AtemApprovalAnswer {
    enum Decision: String { case allowOnce = "allow_once", allowAlways = "allow_always", deny, answer }
    static let mostMessageBytes = 2048
    static let tooLong = "This text is too long. It can have up to 2 KB."

    /// Why the host didn't take an answer to a question or a plan, in our words. The phones have the same.
    static func words(for refusal: AtemSessionRefusal?, from agent: String) -> String {
        if refusal?.code == "stale_target" { return "\(agent) no longer waits for this answer." }
        switch refusal?.detail {
        case "own words need the prompt permission": return "This device can’t send your own words. Choose one of the answers."
        case "one answer for each question", "a question has no answer", "the text is empty": return "Answer every question first."
        case "an answer is stuck in the terminal; finish it there":
            return "An answer is stuck in the terminal. Finish it there, or choose Don’t Answer."
        case "the text is over 2048 bytes": return tooLong
        case "the text has a control character": return "This text has hidden control characters, so it can’t be sent."
        default: return "\(agent) couldn’t take this answer. Try again."
        }
    }

    let approvalID: String
    let decision: Decision
    var ruleID: String?
    var message: String?
    /// One for each question, in order.
    var answers: [AtemAnswer]?

    var payload: AtemSessionJSON {
        var fields: AtemSessionJSON.Object = ["approval_id": .string(approvalID), "decision": .string(decision.rawValue)]
        if let ruleID { fields["rule_id"] = .string(ruleID) }
        if let message { fields["message"] = .string(message) }
        if let answers { fields["answers"] = .array(answers.map(\.json)) }
        return .object(fields)
    }

    /// Whether the card takes this decision. Questions take an answer and no allow.
    func fits(_ card: AtemApprovalRequest) -> Bool {
        guard approvalID == card.approval_id else { return false }
        switch decision {
        case .answer: return card.questions.map { AtemAnswer.fit(answers ?? [], $0) } == true
        case .allowOnce: return card.questions == nil
        case .allowAlways: return card.always_rules.contains { $0.rule_id == ruleID }
        case .deny: return true
        }
    }

    static func validate(_ payload: AtemSessionJSON) throws {
        guard case .object(let fields) = payload,
              Set(fields.keys).isSubset(of: ["approval_id", "decision", "rule_id", "message", "answers"]),
              let id = fields["approval_id"]?.string, AtemSessionWire.uuid(id),
              let raw = fields["decision"]?.string, let decision = Decision(rawValue: raw) else { throw AtemSessionJSON.Invalid.json }
        if decision == .allowAlways {
            try AtemSessionWire.check(fields["rule_id"]?.string.map(AtemSessionWire.opaque) == true)
        } else { try AtemSessionWire.check(fields["rule_id"] == nil) }
        if let message = fields["message"] {
            try AtemSessionWire.check(decision == .deny && message.string.map {
                AtemApprovalRequest.text($0, minimum: 0, maximum: mostMessageBytes, newlines: true, tabs: true)
            } == true)
        }
        if decision == .answer {
            guard case .array(let answers)? = fields["answers"], (1...4).contains(answers.count) else { throw AtemSessionJSON.Invalid.json }
            for answer in answers { _ = try AtemAnswer(answer) }
        } else { try AtemSessionWire.check(fields["answers"] == nil) }
    }
}
