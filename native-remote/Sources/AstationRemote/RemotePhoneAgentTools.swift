import Foundation

/// The phone's Agent Tools page and the MCP servers of its Connections page, answered from the shared store in the
/// pages' own JSON.
public enum RemotePhoneAgentToolsPage {
    /// `call` by the Flutter bridge's name for it: the read, or nil for a save. `revision` is a string to the page, so
    /// an empty one stands for none yet.
    public static func answer(_ call: String, _ args: [String: Any], in store: RemoteCredentialStore) async throws -> [String: Any]? {
        func page(_ read: some Encodable, revision: String?) throws -> [String: Any] {
            try RemotePhoneConnectionPage.json(read).merging(["revision": revision ?? ""]) { $1 }
        }
        func sent<T: Decodable>(_ name: String) throws -> T {
            guard let value: T = RemotePhoneConnectionPage.decode(args[name]) else { throw RemoteChannelError.invalidInput }
            return value
        }
        func text(_ name: String) throws -> String {
            guard let value = args[name] as? String else { throw RemoteChannelError.invalidInput }
            return value
        }
        switch call {
        case "agentTools":
            let read = try await store.agentTools()
            return try page(read, revision: read.revision)
        case "mcpServers":
            let read = try await store.mcpServers()
            return try page(read, revision: read.revision)
        default: break
        }
        let revision = try text("revision").isEmpty ? nil : text("revision")
        switch call {
        case "saveAgentTools":
            let entries: [RemoteAgentTool] = try sent("entries")
            try await store.save(entries, revision: revision)
        case "saveMcpServer":
            let server: RemoteMcpServer = try sent("server")
            try await store.save(server, revision: revision)
        case "changeMcpKey":
            guard let kind = RemoteMcpKey.Kind(rawValue: try text("kind")) else { throw RemoteChannelError.invalidInput }
            try await store.changeKey(of: text("ref"), kind: kind, name: text("name"), value: text("value"), revision: revision)
        case "deleteMcpServer": try await store.deleteMcpServer(text("ref"), revision: revision)
        default: throw RemoteChannelError.invalidInput
        }
        return nil
    }

    /// `readMcpSettings`: the settings that a server's own instructions print, with the values of its keys: for the form
    /// alone.
    public static func pasted(_ text: Any?) throws -> [String: Any] {
        try RemotePhoneConnectionPage.json(RemoteMcpPasted(text as? String ?? ""))
    }

    /// A read or a save that didn't go through, for the Flutter bridge. What the core refuses has its code in `details`,
    /// which the page words; the page shows any other message as it is.
    public static func failure(_ error: Error) -> (code: String, message: String, details: [String: Any]?) {
        switch error {
        case let refusal as RemoteToolsRefusal:
            var details: [String: Any] = ["code": refusal.codeName]
            details["kind"] = refusal.kind?.rawValue
            details["index"] = refusal.index
            return ("tools_refused", "These agent tools can't be saved.", details)
        case let refusal as RemoteMcpRefusal:
            return ("mcp_refused", "This MCP server can't be saved.", try? RemotePhoneConnectionPage.json(refusal))
        default:
            let failure = RemotePhoneCredentialPage.failure(error)
            return (failure.code, failure.message, nil)
        }
    }
}
