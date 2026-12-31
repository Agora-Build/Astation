import AtemClient
import Foundation

// STAND-IN for the client's `host.commands` (session-v1 §R9.19), with the client's own names. The pinned client doesn't
// have them yet, so nothing here reaches a host: with the first one that does, this whole file goes, and nothing else changes.

public protocol CommandRequestProtocol: AnyObject, Sendable {
    /// What is signed and what runs.
    func statement() -> CommandStatement
    func signRequest() -> SignRequest
    func statementBytes() -> Data
    func finish(signature: Data) throws -> CredSigned
}

public struct CommandStatement: Equatable, Hashable, Sendable {
    public var account: String
    public var signer: String
    public var hostId: String
    public var channelId: String
    /// Since this channel's welcome.
    public var ageMs: UInt64
    public var runId: String
    /// nil turns the switch on.
    public var run: CommandRunStatement?

    public init(account: String, signer: String, hostId: String, channelId: String, ageMs: UInt64, runId: String, run: CommandRunStatement?) {
        (self.account, self.signer, self.hostId, self.channelId, self.ageMs, self.runId, self.run) = (account, signer, hostId, channelId, ageMs, runId, run)
    }
}

public struct CommandRunStatement: Equatable, Hashable, Sendable {
    public var sessionId: String
    public var processGen: String
    public var text: String

    public init(sessionId: String, processGen: String, text: String) {
        (self.sessionId, self.processGen, self.text) = (sessionId, processGen, text)
    }
}

public enum CommandTextProblem: Equatable, Hashable, Sendable { case empty, tooLong, controlCharacter, hiddenCharacter, otherSpace, blankAfterBackslash }

public enum CommandMessage: Equatable, Hashable, Sendable {
    case commands(re: String?, on: Bool)
    case command(re: String?, sessionId: String, run: CommandRun)
    case commandRuns(re: String, sessionId: String?, runs: [CommandRun])
    case commandText(re: String, runId: String, from: UInt64, text: String, next: UInt64)
}

public enum CommandRunState: Equatable, Hashable, Sendable { case running, exited, stopped, timedOut, failed }

public struct CommandRun: Equatable, Hashable, Sendable {
    public var runId: String
    public var deviceId: String
    public var text: String
    public var startedAt: UInt64
    public var endedAt: UInt64?
    public var elapsedMs: UInt64
    public var state: CommandRunState
    public var exitCode: UInt8?
    public var size: UInt64

    public init(runId: String, deviceId: String, text: String, startedAt: UInt64, endedAt: UInt64?, elapsedMs: UInt64,
                state: CommandRunState, exitCode: UInt8?, size: UInt64) {
        (self.runId, self.deviceId, self.text, self.startedAt, self.endedAt) = (runId, deviceId, text, startedAt, endedAt)
        (self.elapsedMs, self.state, self.exitCode, self.size) = (elapsedMs, state, exitCode, size)
    }
}

/// The first that applies. The client's own check decides again when the request is built.
public func commandTextProblem(text: String) -> CommandTextProblem? {
    if text.isEmpty { return .empty }
    if text.utf8.count > 16_384 { return .tooLong }
    let scalars = Array(text.unicodeScalars), kinds = scalars.map(\.properties.generalCategory)
    if zip(scalars, kinds).contains(where: { $1 == .control && $0 != "\n" && $0 != "\t" }) { return .controlCharacter }
    for (index, kind) in kinds.enumerated() where [.format, .lineSeparator, .paragraphSeparator].contains(kind) {
        // An emoji and some scripts' words have a joiner inside.
        let joins = [0x200C, 0x200D].contains(scalars[index].value) && index > 0 && index + 1 < scalars.count
        guard joins, isInWord(scalars[index - 1]), isInWord(scalars[index + 1]) else { return .hiddenCharacter }
    }
    if zip(scalars, kinds).contains(where: { $1 == .spaceSeparator && $0 != " " }) { return .otherSpace }
    return text.contains(#/\\[ \t]+\n/#) ? .blankAfterBackslash : nil
}

private func isInWord(_ scalar: Unicode.Scalar) -> Bool {
    let properties = scalar.properties
    return properties.isAlphabetic || [.nonspacingMark, .spacingMark].contains(properties.generalCategory) || properties.isEmoji && !scalar.isASCII
}

public func commandMessageRead(messageJson: String) throws -> CommandMessage { throw notInTheClientYet }

public extension SigningPurpose {
    static var command: SigningPurpose { .hostLock }
}

extension ClientConnection {
    func commandsOnRequest(log: MembershipLog, nowMs: UInt64) throws -> any CommandRequestProtocol { throw notInTheClientYet }
    func commandRunRequest(log: MembershipLog, sessionId: String, text: String, nowMs: UInt64) throws -> any CommandRequestProtocol { throw notInTheClientYet }
    func sendCommandsSet(on: CredSigned?, nowMs: UInt64) throws -> Outgoing { throw notInTheClientYet }
    func sendCommandOpen(sessionId: String?, nowMs: UInt64) throws -> Outgoing { throw notInTheClientYet }
    func sendCommandRun(command: CredSigned, nowMs: UInt64) throws -> Outgoing { throw notInTheClientYet }
    func sendCommandStop(sessionId: String, runId: String, nowMs: UInt64) throws -> Outgoing { throw notInTheClientYet }
    func sendCommandRead(sessionId: String, runId: String, from: UInt64, nowMs: UInt64) throws -> Outgoing { throw notInTheClientYet }
}

private let notInTheClientYet = AtemError.Request(detail: "host feature not available")
