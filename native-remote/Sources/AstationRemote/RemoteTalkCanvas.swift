import Foundation

/// The chat's canvas, as this device has it. What is drawn on it stays there after the discussion.
@MainActor public struct RemoteTalkCanvas {
    /// The owner looks at it now.
    public var isOpen: () -> Bool
    /// What the voice AI sees of it: the JSON object that answers its call.
    public var see: (_ then: @escaping @MainActor (String) -> Void) -> Void
    /// Draws the voice AI's changes at once, a JSON array.
    public var draw: (_ changes: String) -> Void
    /// All of a drawing has come. How many changes were drawn since the last time, and how many didn't fit.
    public var finish: (_ then: @escaping @MainActor (_ drawn: Int, _ leftOut: Int) -> Void) -> Void
    /// Sends the text with the canvas, as `RemoteTalkChat.send` does without.
    public var send: (_ text: String) async throws -> String

    public init(isOpen: @escaping () -> Bool, see: @escaping (@escaping @MainActor (String) -> Void) -> Void, draw: @escaping (String) -> Void,
                finish: @escaping (@escaping @MainActor (Int, Int) -> Void) -> Void, send: @escaping (String) async throws -> String) {
        (self.isOpen, self.see, self.draw, self.finish, self.send) = (isOpen, see, draw, finish, send)
    }
}

/// A piece of JSON that goes through as it is. Only the canvas reads it.
public enum RemoteTalkJSON: Codable, Equatable, Sendable {
    case nothing, flag(Bool), number(Double), text(String), list([RemoteTalkJSON]), fields([String: RemoteTalkJSON])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .nothing }
        else if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let text = try? value.decode(String.self) { self = .text(text) }
        else if let list = try? value.decode([RemoteTalkJSON].self) { self = .list(list) }
        else { self = .fields(try value.decode([String: RemoteTalkJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .nothing: try value.encodeNil()
        case .flag(let flag): try value.encode(flag)
        case .number(let number): try value.encode(number)
        case .text(let text): try value.encode(text)
        case .list(let list): try value.encode(list)
        case .fields(let fields): try value.encode(fields)
        }
    }
}
