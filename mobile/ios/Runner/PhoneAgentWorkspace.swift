import AstationRemote
import AtemClient
import Foundation
import LocalAuthentication
import UIKit

@MainActor
protocol PhoneAgentLink: AnyObject {
  var sessions: [SessionInfo] { get }
  @discardableResult func perform(_ operation: RemoteAgentOperation) throws -> String
  func disconnect()
}

extension RemoteRelayClient: PhoneAgentLink {}

/// One foreground member channel. The UI names the login subject. Only the signed
/// membership and welcome supply the protocol's account, host and attachment.
@MainActor
final class PhoneAgentWorkspace {
  let owner: String
  let host: RemoteWorkHost
  typealias OpenLink = (@escaping () -> Bool, @escaping () async -> Bool,
                        @escaping (RemoteAgentChannel.Event) -> Void) async throws -> PhoneAgentLink
  private let deviceID: String
  private let membership: () throws -> MembershipLog
  private let openLink: OpenLink
  private let current: () -> Bool
  private let changed: () -> Void
  private var relay: PhoneAgentLink?
  private var operation: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var authentication: LAContext?
  private(set) var welcome: WelcomeInfo?
  private(set) var notice: String? = "Connecting to host..."
  private var closed = false
  private var listRequest: String?
  private var registryApplied = false
  private var sessions: [String: AtemSessionDescriptor] = [:]
  private var selected: AtemSessionTarget?
  private var earlierPage: String?
  private var chatTimer: Task<Void, Never>?
  private let dates = ISO8601DateFormatter()

  private lazy var chat = AtemSessionChat(now: { ProcessInfo.processInfo.systemUptime },
    features: { [weak self] in Set(self?.welcome?.features ?? []) },
    send: { [weak self] event in
      guard let self, isCurrent, let relay, let binding = event.binding,
            binding.attachment_gen == welcome?.attachmentGen,
            binding.target == target(for: binding.target.session_id) else { return false }
      // The shared Mac timeline owns opens and resyncs. Use the SDK's encrypted
      // message carrier so only one subscription reopens on a sequence gap.
      guard let bytes = try? JSONEncoder().encode(AgentChatPacket(data: event)) else { return false }
      return (try? relay.perform(.message(String(decoding: bytes, as: UTF8.self)))) != nil
    })

  init(owner: String, host: RemoteWorkHost, deviceID: String, membership: @escaping () throws -> MembershipLog,
       openLink: @escaping OpenLink,
       current: @escaping () -> Bool, changed: @escaping () -> Void) {
    self.deviceID = deviceID
    self.membership = membership
    self.openLink = openLink
    self.owner = owner
    self.host = host
    self.current = current
    self.changed = changed
  }

  private var isCurrent: Bool { !closed && current() && UIApplication.shared.isProtectedDataAvailable }
  var online: Bool { isCurrent && relay != nil && welcome != nil && listRequest == nil && notice == nil }
  var connecting: Bool { isCurrent && !online }

  func connect() {
    operation = Task { [weak self] in
      guard let self else { return }
      do {
        let link = try await openLink({ [weak self] in self?.isCurrent == true },
          { [weak self] in
            guard let self, isCurrent else { return false }
            let auth = LAContext()
            authentication = auth
            defer { authentication = nil }
            return (try? await auth.evaluatePolicy(.deviceOwnerAuthentication,
              localizedReason: "View agents on " + host.atem_device_id + ".")) == true && isCurrent
          }, { [weak self] event in self?.receive(event) })
        guard isCurrent else { link.disconnect(); return }
        relay = link
        if welcome != nil { try requestList() }
      } catch {
        if isCurrent { fail(error.localizedDescription) }
      }
    }
  }

  func close() {
    closed = true
    authentication?.invalidate()
    authentication = nil
    operation?.cancel()
    operation = nil
    deadline?.cancel()
    deadline = nil
    chatTimer?.cancel()
    chatTimer = nil
    relay?.disconnect()
    relay = nil
    welcome = nil
    selected = nil
    listRequest = nil
    sessions.removeAll()
    earlierPage = nil
    chat.reset(sendClose: false)
  }

  private func fail(_ description: String) {
    close()
    notice = description
    changed()
  }

  func matches(_ log: MembershipLog) -> Bool {
    log.accountId() == host.account_id && log.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen
      && (welcome == nil || welcome?.head == log.head())
  }

  private func receive(_ event: RemoteAgentChannel.Event) {
    guard isCurrent else { return }
    switch event {
    case .ready(let info):
      guard info.clientKind == "native", info.accountId == host.account_id,
            info.atemDeviceId == host.atem_device_id, info.hostTrustGen == host.host_trust_gen,
            info.principal == "member:" + deviceID, info.permissions.contains("view"),
            let log = try? membership(), matches(log), log.head() == info.head else {
        fail("The host or its access changed. Refresh the signed device list and reconnect.")
        return
      }
      welcome = info
      notice = "Loading agents..."
      do { if relay != nil { try requestList() } }
      catch { fail("Could not request the host's agents."); return }
      changed()
    // A list is a subscription. Its first sessions snapshot need not carry re.
    // The SDK emits its registry outcome before the corresponding session event.
    case .update(.session(let op, _, _, _)) where op == "sessions" && listRequest != nil && registryApplied:
      listRequest = nil
      deadline?.cancel()
      deadline = nil
      notice = nil
      syncSelection()
      changed()
    case .update(.registry(let outcome)):
      registryApplied = outcome == "applied"
      if registryApplied {
        do {
          let descriptors = try (relay?.sessions ?? []).filter { $0.state == "running" }.map {
            try JSONDecoder().decode(AtemSessionDescriptor.self, from: Data($0.json.utf8))
          }
          sessions = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.session_id, $0) })
        } catch { fail("The host returned an unreadable agent list."); return }
      }
      if outcome == "buffered", listRequest == nil {
        notice = "Refreshing agents..."
        do { try requestList() } catch { fail("Could not refresh the host's agents."); return }
      }
      syncSelection()
      changed()
    case .update(.family(let family, _, let json)) where family == "agentChat":
      guard let selected, selected == target(for: selected.session_id) else { return }
      do {
        let message = try AgentChatPacket.read(Data(json.utf8))
        guard message.agentId == selected.session_id else { return }
        if chat.receive(message) { changed() }
      } catch { fail("The host returned an unreadable chat. Reconnect to reload it.") }
    case .update(.membershipHead(_, let head, _)) where head == welcome?.head: break
    case .update(.membershipHead), .update(.fenced):
      fail("Access changed. Reconnect to check the signed device list.")
    case .update(.error(_, let re, _, _)) where listRequest != nil && re == listRequest:
      fail("The host declined the request to list agents.")
    case .closed(let error):
      fail((error as? RemoteRelayHandshakeError)?.localizedDescription ?? "The host disconnected.")
    default: break
    }
  }

  private func requestList() throws {
    guard let relay else { throw RemoteChannelError.notReady }
    registryApplied = false
    listRequest = try relay.perform(.list)
    deadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(15)) } catch { return }
      if let self, isCurrent, listRequest != nil { fail("The host did not return its agent list.") }
    }
  }

  private func target(for sessionID: String) -> AtemSessionTarget? {
    guard isCurrent, welcome != nil, let session = sessions[sessionID] else { return nil }
    return AtemSessionTarget(account_id: host.account_id, atem_device_id: host.atem_device_id,
      host_trust_gen: host.host_trust_gen, session_id: sessionID, process_gen: session.process_gen)
  }

  private func syncSelection() {
    guard let selected, selected != target(for: selected.session_id) else { return }
    chat.reset(sendClose: false)
    self.selected = nil
    earlierPage = nil
    chatTimer?.cancel()
    chatTimer = nil
  }

  private func presentationTarget(_ target: AtemSessionTarget) -> [String: Any] {
    ["account": owner, "host": target.atem_device_id, "trustGeneration": target.host_trust_gen,
     "session": target.session_id, "processGeneration": target.process_gen]
  }

  func watch(_ input: [String: Any], earlier: Bool) throws {
    guard online, let welcome, let id = input["session"] as? String, let target = target(for: id),
          input["account"] as? String == owner, input["host"] as? String == target.atem_device_id,
          input["trustGeneration"] as? UInt64 == target.host_trust_gen, input["processGeneration"] as? String == target.process_gen,
          welcome.features.contains("chat.history_end"),
          sessions[id]?.capabilities.contains("chat-v1") == true
    else { throw RemoteChannelError.staleLink }
    if earlier {
      guard selected == target, let before = chat.snapshot(target, maximumMessages: 500,
        maximumBytes: 8_388_608)?.messages.first?.messageId,
        let page = chat.history(target, before: before, features: Set(welcome.features)) else { throw RemoteChannelError.notReady }
      earlierPage = page
    } else {
      if selected != target {
        chat.reset()
        earlierPage = nil
      }
      selected = target
      chat.open(AtemSessionBinding(target: target, attachment_gen: welcome.attachmentGen))
    }
    scheduleChatTimeout()
    changed()
  }

  private func scheduleChatTimeout() {
    chatTimer?.cancel()
    chatTimer = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      guard let self, isCurrent else { return }
      chat.tick()
      changed()
    }
  }

  var agents: [[String: Any]] {
    guard online else { return [] }
    return sessions.values.compactMap { session in
      guard let target = target(for: session.session_id) else { return nil }
      let date = Date(timeIntervalSince1970: Double(session.activity_since) / 1000)
      let since = dates.string(from: date)
      return ["target": presentationTarget(target),
        "name": session.cwd_label.isEmpty ? session.session_id : session.cwd_label,
        "provider": session.provider, "activity": session.activity, "lifecycle": "running",
        "updatedAt": since, "preview": "", "connected": true, "canControl": false,
        "chatAvailable": session.capabilities.contains("chat-v1") && welcome?.features.contains("chat.history_end") == true]
    }
  }

  var conversations: [[String: Any]] {
    guard online, let selected, let snapshot = chat.snapshot(selected, maximumMessages: 500, maximumBytes: 8_388_608) else { return [] }
    let messages: [[String: Any]] = snapshot.messages.compactMap { message in
      guard let id = message.messageId, let role = message.role, let date = message.createdAt?.date else { return nil }
      let parts = message.parts ?? []
      let tools = parts.filter { $0.kind == "tool" || $0.kind == "approval" }.prefix(64).map {
        ["title": String(decoding: ($0.name ?? $0.tool ?? "Approval").utf8.prefix(4096), as: UTF8.self),
         "detail": String(decoding: ($0.summary ?? "").utf8.prefix(4096), as: UTF8.self)]
      }
      return ["id": id, "role": role, "createdAt": dates.string(from: date),
        "markdown": parts.compactMap(\.markdown).joined(separator: "\n\n"), "tools": tools]
    }
    let reply = earlierPage.flatMap { chat.reply(selected, pageID: $0) }
    var result: [String: Any] = ["target": presentationTarget(selected), "messages": messages,
      "loading": !snapshot.loaded && !snapshot.closed && snapshot.error == nil,
      "canLoadEarlier": welcome?.features.contains("chat.history") == true && snapshot.loaded && !snapshot.closed
        && snapshot.page?.end == false && !snapshot.locally_truncated && messages.count < 500
        && reply?.pending != true && !messages.isEmpty]
    if snapshot.error != nil || reply?.error != nil { result["notice"] = "Could not load chat history. Reopen the chat to retry." }
    return [result]
  }
}
