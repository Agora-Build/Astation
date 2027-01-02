/// What an app asks the Station's AI: `POST /api/remote/v1/message-ai`, described in relay-server/README.md.
public struct RemoteAIAsk: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case reply, explain, polish, translate, check }

    public struct Said: Codable, Equatable, Sendable {
        public enum From: String, Codable, Sendable { case person, agent }
        public var from: From
        public var text: String

        public init(_ from: From, _ text: String) {
            self.from = from
            self.text = text
        }
    }

    public struct Asked: Codable, Equatable, Sendable {
        public var question: String
        public var answer: String

        public init(question: String, answer: String) {
            self.question = question
            self.answer = answer
        }
    }

    public static let mostBefore = 5

    public var action: Action
    /// The agent's message, the words to polish or translate, or the task to check.
    public var message: String
    /// To answer in, or to translate into.
    public var language: String
    /// The messages just before it, oldest first.
    public var before: [Said]?
    /// The part of the message to explain.
    public var words: String?
    public var asked: [Asked]?
    public var question: String?
    /// How often the task to check repeats.
    public var every_hours: Int?

    public init(_ action: Action, _ message: String, language: String, before: [Said]? = nil, words: String? = nil,
        asked: [Asked]? = nil, question: String? = nil, everyHours: Int? = nil) {
        self.action = action
        self.message = message
        self.language = language
        self.before = before
        self.words = words
        self.asked = asked
        self.question = question
        every_hours = everyHours
    }
}

/// What the AI found in a task before it is sent.
public struct RemoteTaskCheck: Decodable, Equatable, Sendable {
    public enum Verdict: String, Decodable, Sendable {
        case pass
        /// It asks for no work, so it belongs in the chat.
        case chat
        /// What to find, change or make is missing.
        case goal
        /// What to hand back is missing.
        case result
        /// It repeats, and is done after the first run.
        case once
    }

    public var verdict: Verdict
    /// Asks for what is missing. None for `pass` and `chat`.
    public var question: String?
    /// Up to two whole tasks, ready to send.
    public var texts: [String]

    public init(_ verdict: Verdict, question: String? = nil, texts: [String] = []) {
        (self.verdict, self.question, self.texts) = (verdict, question, texts)
    }

    private enum CodingKeys: String, CodingKey { case verdict, question, texts }

    public init(from decoder: Decoder) throws {
        let from = try decoder.container(keyedBy: CodingKeys.self)
        verdict = try from.decode(Verdict.self, forKey: .verdict)
        question = try from.decodeIfPresent(String.self, forKey: .question)
        texts = try from.decodeIfPresent([String].self, forKey: .texts) ?? []
    }
}
