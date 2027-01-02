import AstationRemote
import AtemClient
import Foundation
import UIKit

enum PhoneAgentRequestError: LocalizedError {
  case refused(String)
  var errorDescription: String? { if case .refused(let message) = self { return message }; return nil }
}

@MainActor
protocol PhoneAgentLink: AtemSessionCommandLink {
  @discardableResult func perform(_ operation: RemoteAgentOperation) throws -> String
  func disconnect()
}

extension RemoteRelayClient: PhoneAgentLink {}

struct PhoneRecentChat: Codable, Equatable {
  let target: AtemSessionTarget
  let name: String
  let provider: String
  let activitySince: UInt64

  @MainActor func presentation(owner: String) -> [String: Any] {
    ["target": PhoneAgentWorkspace.presentationTarget(target, owner: owner),
     "name": name, "provider": provider, "activitySince": activitySince]
  }
}

@MainActor
final class PhoneRecentChats {
  private static let limit = 32
  let scope: String
  private let store: RemoteRecoveryStore
  private(set) var entries: [PhoneRecentChat] = []

  static func scope(issuer: String, owner: String, station: String, log: MembershipLog, device: String) -> String {
    hashFields(fields: ["astation-phone-last-chat-v1", issuer, owner, station, log.accountId(), log.genesisHash(), device].map { Data($0.utf8) })
  }

  init(scope: String) throws {
    self.scope = scope
    store = try RemoteRecoveryStore(accountID: scope, operation: "phone-last-chat")
    guard let data = try store.read(), !data.isEmpty else { return }
    guard data.count <= 131072 else { throw RemoteRecoveryError.invalidCheckpoint }
    let rows = try JSONDecoder().decode([PhoneRecentChat].self, from: data)
    guard rows.count <= Self.limit, Set(rows.map(\.target)).count == rows.count,
          rows.allSatisfy({ $0.target.valid && !$0.name.isEmpty && $0.name.utf8.count <= 256 &&
            $0.provider.utf8.count <= 128 && $0.activitySince <= AtemSessionWire.maximumCounter }) else {
      throw RemoteRecoveryError.invalidCheckpoint
    }
    entries = rows
  }

  func remember(_ chat: PhoneRecentChat) throws {
    try save(Array(([chat] + entries.filter { $0.target != chat.target }).prefix(Self.limit)))
  }

  /// What Chats shows until a host is connected: the chats that `online` hosts have now, and those saved of the others.
  static func current(_ saved: [PhoneRecentChat], online: [String: [PhoneRecentChat]]) -> [PhoneRecentChat] {
    let now = Dictionary(online.values.joined().map { ($0.target, $0) }) { first, _ in first }
    let kept = saved.compactMap { online[$0.target.atem_device_id] == nil ? $0 : now[$0.target] }
    let known = Set(kept.map(\.target))
    let new = now.values.filter { !known.contains($0.target) }
      .sorted { ($1.activitySince, $0.target.session_id) < ($0.activitySince, $1.target.session_id) }
    return Array((kept + new).prefix(limit))
  }

  func save(_ next: [PhoneRecentChat]) throws {
    guard next != entries else { return }
    try store.write(JSONEncoder().encode(next))
    entries = next
  }
}

/// Whether what this phone protects can't be read now. Tests lock it.
@MainActor
enum PhoneLock {
  static var isLocked = { !UIApplication.shared.isProtectedDataAvailable }
}

/// One host's member channel. The UI names the login subject. Only the signed
/// membership and welcome supply the protocol's account, host and attachment.
@MainActor
final class PhoneAgentWorkspace {
  let owner: String
  let host: RemoteWorkHost
  /// `quietly`: under the confirmation of the try before, without asking the owner again.
  typealias OpenLink = (_ quietly: Bool, @escaping () -> Bool, @escaping (RemoteAgentChannel.Event) -> Void) async throws -> PhoneAgentLink
  private let deviceID: String
  private let membership: () throws -> MembershipLog
  private let openLink: OpenLink
  private let current: () -> Bool
  private let changed: () -> Void
  private var relay: PhoneAgentLink?
  private var operation: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private(set) var welcome: WelcomeInfo?
  private(set) var notice: String? = "Connecting to host..."
  /// The attempt failed or its session ended with an error. Not when the owner didn't confirm, or this app closed it.
  private(set) var failed = false
  /// The owner said No to the prompt that every opening host shares.
  var declined: (() -> Void)?
  /// A running discussion is or was about this chat, by Flutter's name for it.
  var discusses: ([String: Any]) -> Bool = { _ in false }
  /// The host's own word on its lock: from its welcome, then each `cred_changed`.
  var credReported: ((CredState?) -> Void)?
  /// The channel is ready, and then each change of the host's messages and tasks, and of its agents.
  var channelReady: (() -> Void)?
  var activityChanged: ((ActivityEntry) -> Void)?
  /// How many of the host's items it said changed on this connection.
  private(set) var activityChanges = 0
  /// How busy the host is, as it last said on this connection.
  private(set) var load: MachineLoad?
  var agentsChanged: (() -> Void)?
  /// A host's `workspace_list` answer, once a connection on a manager's phone: it names the repos the host has.
  var workspacesListed: (([String: Any]) -> Void)?
  private var workspacesAsked = false
  private var closed = false
  /// How often in a row the host answered `busy` in place of a welcome.
  private var refusals = 0
  private(set) var sessionClient: AtemSessionClient?
  private var lastInterrupt: (target: AtemSessionTarget, review: String, request: String)?
  private var hostWork: RemoteHostWork?
  /// The host's messages and tasks, from its welcome until the channel closes.
  private var items: RemoteHostItems?
  /// Outlives this channel: what the phone sent shows for the app's whole run.
  private let tasks: RemoteAgentTasks
  /// Outlives this channel too.
  private let schedules: PhoneSchedules
  /// And so do the files, which go on over the next one.
  private let files: ChatFileSender
  /// And the host's shell commands.
  private let commands: AtemSessionCommands
  private var route: RemoteTerminalConnection?
  private var selected: AtemSessionTarget?
  private var controlRequest: (target: AtemSessionTarget, attachment: String, answer: CheckedContinuation<Bool, Never>)?
  private var earlierPage: String?
  private var timer: Task<Void, Never>?
  private let dates = ISO8601DateFormatter()
  private let openJournal: (MembershipLog, String) throws -> AtemSessionJournal
  private let openLaunchStore: () throws -> RemoteRecoveryStore

  private struct ReceiptWaiter {
    let requestID: String
    let continuation: CheckedContinuation<[String: Any], Never>
    let timeout: Task<Void, Never>
  }
  private var waiters: [UUID: ReceiptWaiter] = [:]
  private struct Review<Value: Equatable> {
    let value: Value
    let enabled: Bool
    let id = UUID().uuidString
  }
  private var requests: [String: Review<AtemApprovalRequest>] = [:]
  private var reviewedRules: [AtemSessionTarget: [String: Review<AtemApprovalRule>]] = [:]

  static func protectedJournal(_ log: MembershipLog, _ deviceID: String) throws -> AtemSessionJournal {
    journal(in: try RemoteRecoveryStore(chatReceiptsAccount: log.accountId(), genesisHash: log.genesisHash(), deviceID: deviceID))
  }

  /// What comes while the phone is locked is saved with the next change after that.
  static func journal(in store: RemoteRecoveryStore) -> AtemSessionJournal {
    AtemSessionJournal(load: {
      guard let data = try store.read() else { return .init() }
      guard data.count <= 4_194_304 else { throw AtemSessionJSON.Invalid.limit }
      return try JSONDecoder().decode(AtemSessionJournal.Snapshot.self, from: data)
    }, save: { if !PhoneLock.isLocked() { try store.write(JSONEncoder().encode($0)) } })
  }

  init(owner: String, host: RemoteWorkHost, deviceID: String, tasks: RemoteAgentTasks, schedules: PhoneSchedules,
       files: ChatFileSender, commands: AtemSessionCommands, membership: @escaping () throws -> MembershipLog,
       openJournal: @escaping (MembershipLog, String) throws -> AtemSessionJournal,
       openLaunchStore: @escaping () throws -> RemoteRecoveryStore,
       openLink: @escaping OpenLink,
       current: @escaping () -> Bool, changed: @escaping () -> Void) {
    self.openJournal = openJournal
    self.openLaunchStore = openLaunchStore
    self.deviceID = deviceID
    self.tasks = tasks
    self.schedules = schedules
    self.files = files
    self.commands = commands
    self.membership = membership
    self.openLink = openLink
    self.owner = owner
    self.host = host
    self.current = current
    self.changed = changed
  }

  private var isCurrent: Bool { !closed && current() }

  nonisolated static func counter(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          ["c", "C", "s", "S", "i", "I", "l", "L", "q", "Q"].contains(String(cString: number.objCType)),
          number.int64Value >= 0, number.uint64Value <= AtemSessionWire.maximumCounter else { return nil }
    return number.uint64Value
  }
  var online: Bool { isCurrent && sessionClient?.hasRegistrySnapshot == true }
  var connecting: Bool { isCurrent && !online }

  func connect() {
    failed = false
    operation = Task { [weak self] in
      guard let self else { return }
      do {
        if refusals > 0 { try await Task.sleep(for: .seconds(RemoteHostBusy.pause())) }
        let link = try await openLink(refusals > 0, { [weak self] in self?.isCurrent == true }, { [weak self] event in self?.receive(event) })
        guard isCurrent else { link.disconnect(); return }
        relay = link
        try startSessionClientIfReady()
      } catch let error as RemoteOwnerAuthenticationError {
        guard isCurrent else { return }
        cancelled()
        if error == .denied { declined?() }
      } catch {
        if isCurrent { fail(error.localizedDescription) }
      }
    }
  }

  /// Ends a host that hasn't opened yet: the owner declined.
  func decline() {
    if isCurrent, relay == nil { cancelled() }
  }

  private func cancelled() { fail("Connection cancelled. Select the host to try again.", failed: false) }

  func close() {
    closed = true
    operation?.cancel()
    operation = nil
    deadline?.cancel()
    deadline = nil
    timer?.cancel()
    timer = nil
    if let relay { commands.disconnected(relay) }
    relay?.disconnect()
    relay = nil
    welcome = nil
    requests.removeAll()
    reviewedRules.removeAll()
    selected = nil
    finishControlRequest()
    for key in Array(waiters.keys) { finishWaiting(key) }
    route = nil
    sessionClient?.endAnyways()
    sessionClient = nil
    hostWork?.onChange = nil
    hostWork?.connected(host: nil, attachment: nil, features: [], control: false)
    hostWork = nil
    items?.disconnected()
    items = nil
    earlierPage = nil
  }

  private func fail(_ description: String, failed: Bool = true) {
    close()
    notice = description
    self.failed = failed
    changed()
  }

  /// `host_lock`. A host this channel can't give it to reads its lock from the Station.
  func sendHostLock(_ lock: RemoteCredentialSigned) {
    guard isCurrent, welcome?.features.contains("host.creds") == true, let relay else { return }
    _ = try? relay.perform(.hostLock(lock))
  }

  /// Agents' requests, on a host whose welcome lists `host.creds`.
  var requestItems: RemoteHostItems? {
    isCurrent && relay != nil && welcome?.features.contains("host.creds") == true ? items : nil
  }

  /// The host's agents by session, once it has listed them.
  var sessionAgents: [String: RemoteAgentRequests.Agent]? {
    guard online, let sessionClient else { return nil }
    return sessionClient.registry.compactMapValues {
      RemoteAgentRequests.Agent(provider: $0.provider, process: $0.process_gen, group: $0.group_id, state: $0.state)
    }
  }

  func matches(_ log: MembershipLog) -> Bool {
    log.accountId() == host.account_id && log.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen
      && (welcome == nil || welcome?.head == log.head())
  }

  private func receive(_ event: RemoteAgentChannel.Event) {
    guard isCurrent else { return }
    if case .update(.error(_, _, _, let json)) = event,
       let held = RemoteHostNeedsUpdate.message(errorJSON: json, host: host.atem_device_id) { fail(held); return }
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
      let items = RemoteHostItems(host: host) { [weak self] operation in
        guard let self, isCurrent, let relay else { throw RemoteChannelError.staleLink }
        return try relay.perform(operation)
      }
      items.onChanged = { [weak self] entry in
        guard let self else { return }
        // A schedule's runs are inside it, not among the agent's tasks.
        if entry.scheduleId == nil { tasks.take(entry) }
        activityChanged?(entry)
        changed()
      }
      items.onReadAll = { [weak self] in self?.tasks.readAll() }
      items.onSchedule = { [weak self] schedule in
        self?.schedules.take(schedule)
        self?.changed()
      }
      self.items = items
      notice = "Loading agents..."
      do { try startSessionClientIfReady() }
      catch { fail("Could not open the saved session journal. Reconnect to try again."); return }
      changed()
      credReported?(info.cred)
    case .update(let update) where items?.receive(update) == true:
      if case .family("session", "activity_changed", _) = update {
        activityChanges += 1
        changed()
      }
    case .update(.family("session", let op, let json)) where commands.receive(op: op, json: json): break
    case .update(.error(let code, let re?, let detail, _)) where commands.refused(re: re, code: code, detail: detail): break
    case .update(.error(_, _, _, let json)) where hostWork?.receive(json) == true: break
    case .update(.session(_, _, _, let json)), .update(.error(_, _, _, let json)):
      guard let sessionClient, let route else { return }
      do { sessionClient.receive(try AtemSessionPacket.read(json), from: route) }
      catch { fail("The host returned an unreadable session message.") }
    case .update(.family(let family, _, let json)) where family == "agentChat":
      guard let sessionClient, let route else { return }
      do { sessionClient.receiveChat(try AgentChatPacket.read(Data(json.utf8)), from: route) }
      catch { fail("The host returned an unreadable chat. Reconnect to reload it.") }
    case .update(.credChanged(let cred)): credReported?(cred)
    case .update(.family("session", "load", let json)):
      guard let load = try? loadRead(messageJson: json), load != self.load else { return }
      self.load = load
      changed()
    case .update(.family(let family, let op, let json)) where family == "session" && op == "host_work_result":
      _ = hostWork?.receive(json)
    case .update(.membershipHead(_, let head, _)) where head == welcome?.head: break
    case .update(.membershipHead), .update(.fenced):
      fail("Access changed. Reconnect to check the signed device list.")
    case .closed(let error) where welcome == nil && RemoteHostBusy.refused(error) && refusals + 1 < RemoteHostBusy.limit:
      refusals += 1
      relay?.disconnect()
      relay = nil
      connect()
    case .closed(let error):
      fail(RemoteHostRecoveryWait.message(for: error) ?? RemoteHostNeedsUpdate.message(for: error, host: host.atem_device_id)
        ?? (error as? RemoteRelayHandshakeError)?.localizedDescription ?? "The host disconnected.")
    default: break
    }
  }

  private func startSessionClientIfReady() throws {
    guard isCurrent, let welcome, let relay, sessionClient == nil else { return }
    let log = try membership()
    guard matches(log) else { throw RemoteChannelError.staleLink }
    let journal = try openJournal(log, deviceID)
    guard !journal.loadFailed else { throw RemoteRecoveryError.invalidCheckpoint }
    let route = RemoteTerminalConnection(clientId: welcome.channelId, connectionId: welcome.attachmentGen)
    let context = AtemSessionContext(route: route, account: host.account_id, device: host.atem_device_id, pairingSession: deviceID)
    self.route = route
    let client = AtemSessionClient(context: { [weak self] in self?.isCurrent == true ? context : nil },
      send: { [weak self] message, source in
        guard let packet = try? AtemSessionPacket(message) else { return false }
        return self?.transmit(packet, from: source) == true
      }, journal: journal, observeAllChats: false, files: files, sendChat: { [weak self] message, source in
        self?.transmit(AgentChatPacket(data: message), from: source) == true
      }, openChannel: { _ in })
    sessionClient = client
    commands.connected(relay, runtime: welcome.runtimeGen,
      offered: welcome.features.contains("host.commands") && welcome.permissions.contains("control"),
      manages: log.member(deviceId: deviceID)?.roles.contains("manage") == true)
    client.isDiscussed = { [weak self] target in self.map { $0.discusses($0.presentationTarget(target)) } == true }
    client.keepsControl = { [weak self] target in
      self?.selected == target && UIApplication.shared.applicationState == .active
    }
    client.onChange = { [weak self, weak client] in
      guard let self, isCurrent, let client, sessionClient === client else { return }
      if client.phase == .failed { fail(client.status); return }
      updateReviews(client)
      if let selected, client.target(sessionId: selected.session_id, process: selected.process_gen) != selected {
        self.selected = nil
        earlierPage = nil
      }
      if client.hasRegistrySnapshot {
        deadline?.cancel()
        deadline = nil
        notice = nil
      } else if client.phase == .ready && deadline == nil {
        notice = "Loading agents..."
        deadline = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(15)) } catch { return }
          if let self, isCurrent, !online { fail("The host did not return its agent list.") }
        }
      }
      finishControlRequest()
      for key in Array(waiters.keys) {
        if let waiter = waiters[key], let record = record(waiter.requestID), record.receipt != nil || record.refusal != nil {
          finishWaiting(key)
        }
      }
      agentsChanged?()
      changed()
    }
    client.start()
    client.channelWelcomed(.authenticatedWelcome(welcome), from: route)
    guard isCurrent else { return }
    refreshProfiles()
    // A hint may have come while no channel was open.
    if readsTasks { items?.readAll() } else { tasks.unfinished.forEach(queryTask) }
    if takesSchedules, let items {
      Task { [weak self] in
        await self?.schedules.read(over: items)
        self?.changed()
      }
    }
    channelReady?()
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        guard let self else { return }
        guard isCurrent else { finishControlRequest(); return }
        sessionClient?.tick()
        finishControlRequest()
        hostWork?.tick()
        items?.tick()
      }
    }
  }

  /// `activity_list {group_id, after}`: one page of the group's messages and tasks as this host lists them.
  func groupActivity(group: String, after: UInt64, completion: @escaping RemoteHostItems.Answer<ActivityPage>) {
    guard isCurrent, let items else { completion(.failure(.unavailable)); return }
    items.list(group: group, after: after, completion: completion)
  }

  /// The owner's Cancel, Resume (Try Again) or Mark Done on an item, by the request's name.
  func sendWorkRequest(_ request: String, id: String, completion: @escaping RemoteHostItems.Answer<ItemInfo>) {
    guard isCurrent, let items else { completion(.failure(.unavailable)); return }
    items.decide(request, id: id) { [weak self] answer in
      if case .success(let item) = answer, let self {
        tasks.take(item)
        changed()
        if !readsTasks { queryTask(id) }
      }
      completion(answer)
    }
  }

  /// A manager's phone reads its agents' tasks in the host's activity list. Any other shows what it sent in this
  /// run, and asks about each.
  private var readsTasks: Bool {
    welcome?.features.contains("host.activity") == true && welcome?.permissions.contains("manage") == true
  }

  private func queryTask(_ id: String) {
    guard isCurrent, let items, tasks.lists(id) else { return }
    items.query(taskID: id) { [weak self] answer in
      guard let self, case .success(let item) = answer else { return }
      tasks.take(item)
      changed()
    }
  }

  /// A verified hint about one of this phone's tasks: only a reason to read it again.
  func taskHinted(_ hint: RemoteTaskHint) {
    guard isCurrent, hint.host == host else { return }
    if readsTasks { items?.readAll() } else { queryTask(hint.taskID) }
  }

  func refreshHostDetails() {
    guard isCurrent else { return }
    refreshProfiles()
  }

  private func refreshProfiles() {
    guard isCurrent, let welcome, relay != nil, hostWork?.loadingProfiles != true, !profileReconnectRequired else { return }
    if let hostWork { hostWork.refreshProfiles(); return }
    let work = Self.launchTracker(for: host, store: Result { try openLaunchStore() }) { [weak self] json in
      guard let self, isCurrent, let relay else { return false }
      return (try? relay.perform(.message(json))) != nil
    }
    hostWork = work
    work.onChange = { [weak self] in
      self?.changed()
      self?.listWorkspacesOnce()
    }
    work.onStarted = { [weak self] launch in
      guard let self, isCurrent, let client = sessionClient else { return }
      let row = client.registry[launch.session_id]
      if row?.process_gen != launch.process_gen || row?.state != "running" {
        client.requestSessionList()
      }
    }
    work.connected(host: host, attachment: welcome.attachmentGen,
      features: Set(welcome.features).intersection(["host.launch", "host.workspaces", "host.agent_options"]),
      control: welcome.permissions.contains("control"))
  }

  private func listWorkspacesOnce() {
    guard !workspacesAsked, welcome?.permissions.contains("manage") == true, let hostWork,
          hostWork.workspaceAttachment != nil, !hostWork.loadingProfiles, !hostWork.profiles.isEmpty else { return }
    workspacesAsked = true
    Task { [weak self] in
      guard let listing = await hostWork.listWorkspaces(), let self, isCurrent else { return }
      workspacesListed?(listing)
    }
  }

  /// Gives the open agent a task. Answers once the host has it.
  func sendTask(_ input: [String: Any], text: String, deadline: UInt64) async throws -> [String: Any] {
    let target = try checkedTarget(input)
    guard let client = sessionClient, let items, selected == target, client.canSendTask(target), !text.isEmpty,
          matches(try membership()) else { throw RemoteChannelError.staleLink }
    let task: ActivityEntry = try await withCheckedThrowingContinuation { reply in
      items.enqueue(session: target.session_id, process: target.process_gen, prompt: text, deadline: deadline,
        device: deviceID) { answer in
        reply.resume(with: answer.mapError { PhoneAgentRequestError.refused(RemoteHostItems.failure($0).message) })
      }
    }
    tasks.sent(task, words: text)
    changed()
    return ["taskId": task.id]
  }

  private var takesSchedules: Bool {
    welcome?.features.contains("host.schedules") == true && welcome?.permissions.contains("control") == true
  }

  /// The host repeats tasks, and this phone may say so now.
  var canSchedule: Bool { online && takesSchedules }

  /// Flutter's `schedule`, `saveSchedule` and `actOnSchedule`.
  func schedule(_ method: String, _ args: [String: Any]) async throws -> [String: Any] {
    guard canSchedule, let items, matches(try membership()) else { throw RemoteHostReadError.unavailable }
    defer { changed() }
    return try await schedules.answer(method, args, over: items) { target in
      let agent = try checkedTarget(target)
      return ScheduleSession(sessionId: agent.session_id, processGen: agent.process_gen)
    }
  }

  /// Delete: this phone stops showing a task that is over.
  func removeTask(_ input: [String: Any], taskID: String) throws {
    _ = try checkedTarget(input)
    guard tasks.hide(taskID) else {
      throw PhoneAgentRequestError.refused("Only a completed or cancelled task can be deleted.")
    }
    changed()
  }

  private func taskPresentation(_ target: AtemSessionTarget) -> [String: Any] {
    var out: [String: Any] = ["tasks": tasks.presentation(session: target.session_id, device: deviceID)]
    if welcome?.permissions.contains("control") == true { out["canSendTask"] = sessionClient?.canSendTask(target) == true }
    else { out["taskNotice"] = "Tasks need control access on this phone." }
    return out
  }

  static func launchTracker(for host: RemoteWorkHost, store: Result<RemoteRecoveryStore, Error>,
                            send: @escaping (String) -> Bool) -> RemoteHostWork {
    RemoteHostWork(load: {
      guard let bytes = try store.get().read() else { return [] }
      _ = try AtemSessionJSON.parse(bytes, limit: 4_194_304)
      let records = try JSONDecoder().decode([RemoteLaunchRecord].self, from: bytes)
      guard records.allSatisfy({ $0.host == host && ($0.status == nil || $0.refusal == nil) }) else {
        throw RemoteRecoveryError.invalidCheckpoint
      }
      return records
    }, save: { records in
      let bytes = try JSONEncoder().encode(records)
      guard bytes.count <= 4_194_304 else { throw RemoteRecoveryError.invalidCheckpoint }
      try store.get().write(bytes)
    }, send: send)
  }

  /// On a host listing `host.agent_options`, a profile is offered only with its modes and models.
  private var optionsIncomplete: Bool {
    guard let work = hostWork, work.supportsAgentOptions else { return false }
    return work.agentOptionsFailed || work.profiles.contains { work.agentOptions(for: $0) == nil }
  }

  var profiles: [[String: Any]] {
    guard online, let work = hostWork, work.available, !work.needsReconnect, !work.loadingProfiles,
          !optionsIncomplete else { return [] }
    return work.profiles.map { profile in
      var row: [String: Any] = ["host": host.atem_device_id, "id": profile.id, "revision": profile.revision,
                                "name": profile.label, "provider": profile.provider]
      if let options = work.agentOptions(for: profile) {
        row["auth"] = options.auth
        row["models"] = options.models
        row["model"] = options.model
      }
      return row
    }
  }

  var profileNotice: String? {
    guard online, let work = hostWork else { return nil }
    if welcome?.permissions.contains("control") != true { return "Control access is required to launch an agent." }
    if !work.available { return "Remote launch is disabled on this Atem." }
    if work.storageFailed { return work.status }
    if work.needsReconnect { return "Atem did not return its profiles. Reconnect to try again." }
    if work.loadingProfiles { return "Loading agent profiles..." }
    if optionsIncomplete { return "Atem did not return each profile's sign-in options. Refresh to try again." }
    if work.profiles.isEmpty { return work.status }
    return nil
  }
  var profileReconnectRequired: Bool { hostWork?.needsReconnect == true || hostWork?.storageFailed == true }

  var supportsWorkspaces: Bool {
    online && welcome?.features.contains("host.workspaces") == true && hostWork?.available == true && !profileReconnectRequired
  }

  func readWorkspaces(folder: (root: String, path: String)?,
      completion: @escaping (Result<[String: Any], RemoteHostReadError>) -> Void) {
    guard supportsWorkspaces, let hostWork else { completion(.failure(.unavailable)); return }
    hostWork.readWorkspaces(folder: folder, completion: completion)
  }

  private func presentLaunch(_ record: RemoteLaunchRecord) -> [String: Any]? {
    var row: [String: Any] = ["requestId": record.requestID,
      "status": record.refusal == nil ? (record.status?.state.rawValue ?? "pending") : "refused"]
    if let code = record.refusal { row["refusalCode"] = code }
    if let status = record.status {
      let target = AtemSessionTarget(account_id: host.account_id, atem_device_id: host.atem_device_id,
        host_trust_gen: host.host_trust_gen, session_id: status.session_id, process_gen: status.process_gen)
      guard target.valid else { return nil }
      row["target"] = presentationTarget(target)
      if status.state == .failed, let detail = status.detail { row["detail"] = detail }
    }
    if let report = record.report { row["report"] = Self.presentReport(report) }
    return row
  }

  static func presentReport(_ report: RemoteLaunchReport) -> [String: Any] {
    var row: [String: Any] = ["mode": report.auth.mode, "check": report.auth.check]
    row["model"] = report.model
    row["refusal"] = report.refusal
    if let signIn = report.sign_in {
      var link: [String: Any] = ["provider": signIn.provider, "state": signIn.state, "expiresAt": signIn.expires_at]
      link["kinds"] = signIn.kinds
      link["url"] = signIn.url
      link["domain"] = signIn.domain
      link["code"] = signIn.code
      link["userCode"] = signIn.user_code
      row["signIn"] = link
    }
    return row
  }

  var lastLaunch: [String: Any]? {
    guard online, let work = hostWork, work.available, !work.storageFailed,
          let record = work.currentLaunches.first else { return nil }
    return presentLaunch(record)
  }

  func checkLaunch(requestID: String) throws -> [String: Any] {
    guard online, let record = hostWork?.checkLaunch(requestID: requestID),
          let receipt = presentLaunch(record) else { throw RemoteChannelError.notReady }
    return receipt
  }

  func launch(profile id: String, revision: UInt64, workspace: [String: String],
              auth: String?, model: String?, group: String?) throws -> [String: Any] {
    guard online, welcome?.features.contains("host.workspaces") == true, let work = hostWork,
          !work.loadingProfiles, let profile = work.profiles.first(where: { $0.id == id && $0.revision == revision }),
          Set(workspace.keys) == ["id"] || Set(workspace.keys) == ["root", "path"],
          let request = work.launch(profile, workspace: workspace, auth: auth, model: model, group: group),
          let record = work.currentLaunches.first(where: { $0.requestID == request }),
          let receipt = presentLaunch(record) else { throw RemoteChannelError.notReady }
    return receipt
  }

  /// Sends one sign-in step and waits briefly for the host's report; the pasted code is never kept.
  func signIn(requestID: String, _ action: RemoteLaunchSignInAction) async throws -> [String: Any] {
    guard online, let work = hostWork, work.signIn(requestID: requestID, action) else {
      throw PhoneAgentRequestError.refused(hostWork?.signInStatus ?? "The sign-in moved on. Check the latest step and try again.")
    }
    for _ in 0..<80 where work.isSigningIn(requestID: requestID) {
      try await Task.sleep(for: .milliseconds(100))
      guard isCurrent, hostWork === work else { throw RemoteChannelError.staleLink }
    }
    if let status = work.signInStatus { throw PhoneAgentRequestError.refused(status) }
    return try checkLaunch(requestID: requestID)
  }

  private func transmit(_ packet: some Encodable, from source: RemoteTerminalConnection) -> Bool {
    guard isCurrent, source == route, let relay, let bytes = try? JSONEncoder().encode(packet) else { return false }
    return (try? relay.perform(.message(String(decoding: bytes, as: UTF8.self)))) != nil
  }

  private func checkedTarget(_ input: [String: Any]) throws -> AtemSessionTarget {
    guard online, let id = input["session"] as? String, let process = input["processGeneration"] as? String,
          let target = sessionClient?.target(sessionId: id, process: process),
          input["account"] as? String == owner, input["host"] as? String == host.atem_device_id,
          Self.counter(input["trustGeneration"]) == host.host_trust_gen else { throw RemoteChannelError.staleLink }
    return target
  }

  static func presentationTarget(_ target: AtemSessionTarget, owner: String) -> [String: Any] {
    ["account": owner, "host": target.atem_device_id, "trustGeneration": target.host_trust_gen,
     "session": target.session_id, "processGeneration": target.process_gen]
  }

  private func presentationTarget(_ target: AtemSessionTarget) -> [String: Any] {
    Self.presentationTarget(target, owner: owner)
  }

  func recentChat(_ target: AtemSessionTarget) -> PhoneRecentChat? {
    guard online, let row = sessionClient?.registry[target.session_id], row.state == "running",
          row.process_gen == target.process_gen, row.capabilities.contains("chat-v1"),
          welcome?.features.contains("chat.history_end") == true else { return nil }
    return PhoneRecentChat(target: target, name: row.cwd_label.isEmpty ? row.session_id : row.cwd_label,
      provider: row.provider, activitySince: row.activity_since)
  }

  var recentChats: [PhoneRecentChat] {
    guard let client = sessionClient else { return [] }
    return client.registry.values.compactMap { client.target(sessionId: $0.session_id, process: $0.process_gen).flatMap(recentChat) }
  }

  var openedConversation: PhoneRecentChat? { selected.flatMap(recentChat) }
  var hasOpenChat: Bool { selected != nil }

  func watch(_ input: [String: Any], earlier: Bool) throws {
    let target = try checkedTarget(input)
    guard let client = sessionClient, client.registry[target.session_id]?.state == "running" else { throw RemoteChannelError.staleLink }
    if earlier {
      guard selected == target, let snapshot = client.activitySnapshot(target),
            let first = snapshot.messages.first?.messageId, !snapshot.locally_truncated, snapshot.messages.count < 500 else {
        throw RemoteChannelError.notReady
      }
      let previous = earlierPage.flatMap { client.chatPage(target, pageID: $0) }
      guard previous?.pending != true else { return }
      let next = previous?.page?.next
      guard let page = client.chatHistory(target, before: next == nil ? first : nil, next: next, replacing: earlierPage) else {
        throw RemoteChannelError.notReady
      }
      earlierPage = page
    } else {
      if let selected, selected != target { client.leaveChat(selected) }
      guard client.readChat(target, retryFailed: true) != nil else { throw RemoteChannelError.notReady }
      if selected != target { earlierPage = nil }
      selected = target
    }
    changed()
  }

  func leave(_ input: [String: Any]) {
    guard let selected, let target = try? checkedTarget(input), target == selected else { return }
    leaveChat()
  }

  func leaveChat() {
    guard let selected else { return }
    self.selected = nil
    earlierPage = nil
    sessionClient?.leaveChat(selected)
    changed()
  }

  func leaveDiscussedChats() { sessionClient?.syncChats() }

  private func record(_ requestID: String) -> AtemSessionRequestRecord? {
    sessionClient?.journal.snapshot.requests.last { $0.requestId == requestID }
  }

  private func result(_ requestID: String) -> [String: Any] {
    if let item = record(requestID) {
      if let receipt = item.receipt {
        var result = ["requestId": requestID, "status": receipt.state.rawValue]
        result["detail"] = receipt.detail
        return result
      }
      if let refusal = item.refusal {
        return ["requestId":requestID, "status":"rejected", "detail":refusal.detail ?? refusal.code]
      }
    }
    return ["requestId":requestID, "status":"pending", "detail":"Waiting for the host's receipt."]
  }

  private func finishWaiting(_ key: UUID) {
    guard let waiter = waiters.removeValue(forKey: key) else { return }
    waiter.timeout.cancel()
    waiter.continuation.resume(returning: result(waiter.requestID))
  }

  private func firstAnswer(_ id: String) async -> [String: Any] {
    guard isCurrent, let item = record(id), item.receipt == nil, item.refusal == nil else { return result(id) }
    return await withCheckedContinuation { continuation in
      let key = UUID()
      let timeout = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(8)) } catch { return }
        self?.finishWaiting(key)
      }
      waiters[key] = ReceiptWaiter(requestID: id, continuation: continuation, timeout: timeout)
    }
  }

  /// Sends a message, once the host has its files. It goes on by itself, also when the chat is left.
  func send(_ input: [String: Any], text: String, files picked: [ChatFileDraft]) throws {
    guard text.utf8.count <= 32_768 else { throw PhoneAgentRequestError.refused("This message is too long.") }
    let target = try checkedTarget(input)
    guard selected == target, try canSend(to: target), !text.isEmpty || !picked.isEmpty, picked.count <= ChatFileDraft.maximumFiles else { throw RemoteChannelError.staleLink }
    files.send(text, files: picked, to: target, through: sessionClient)
  }

  /// The chat that a `!` command is for. What is in the way, the command's own question says.
  func commandChat(_ input: [String: Any], host name: String) -> AtemSessionCommands.Chat {
    let session = input["session"] as? String ?? ""
    let target = AtemSessionTarget(account_id: host.account_id, atem_device_id: host.atem_device_id, host_trust_gen: host.host_trust_gen,
      session_id: session, process_gen: input["processGeneration"] as? String ?? "")
    return .init(target: target, client: online ? sessionClient : nil, sender: files, host: name,
      hasTask: tasks.presentation(session: session, device: deviceID).contains { $0["status"] as? String == "working" }
        || schedules.works(in: session))
  }

  private func canSend(to target: AtemSessionTarget) throws -> Bool {
    guard let client = sessionClient, welcome?.permissions.contains("control") == true, client.hasChat(target) else { return false }
    // A locked phone can't read its device list, and so hasn't changed it.
    return try PhoneLock.isLocked() || matches(membership())
  }

  /// The open chat for a discussion about it, which outlives this connection: `connection` finds the one that is there now.
  func discussed(_ input: [String: Any], _ about: RemoteTalkContext, connection: @escaping () -> PhoneAgentWorkspace?) throws -> AgentTalkChat {
    guard let target = try? checkedTarget(input), selected == target, (try? canSend(to: target)) == true else { throw AgentTalkChat.Refused() }
    let client = { connection()?.sessionClient.flatMap { $0.target(sessionId: target.session_id, process: target.process_gen) == target ? $0 : nil } }
    return AgentTalkChat(sender: files, .init(
      target: { target },
      open: { (try? connection()?.canSend(to: target)) == true ? target : nil },
      client: { _ in client() },
      about: {
        var about = about
        about.status = client()?.registry[target.session_id]?.activity.capitalized ?? "Stopped"
        return about
      },
      approvals: { _ in
        Set((connection()?.requests ?? [:]).values.map(\.value).filter { $0.session_id == target.session_id && $0.process_gen == target.process_gen }
          .map(\.approval_id))
      }))
  }

  private func controlLease(_ target: AtemSessionTarget, client: AtemSessionClient) -> String? {
    guard online, selected == target, let row = client.registry[target.session_id], row.capabilities.contains("chat-v1"),
          let binding = client.binding(for: target, mutation: true),
          let epoch = binding.lease_epoch else { return nil }
    return "\(binding.attachment_gen)/\(epoch)"
  }

  private func requestControlAttachment(_ target: AtemSessionTarget, client: AtemSessionClient) -> String? {
    guard online, selected == target, controlRequest == nil, !client.acquiring(target), !client.controls(target),
          welcome?.permissions.contains("control") == true, let row = client.registry[target.session_id],
          row.state == "running", row.capabilities.contains("chat-v1") else { return nil }
    return client.binding(for: target, mutation: false)?.attachment_gen
  }

  func requestControl(_ input: [String: Any], attachment: String) async throws -> Bool {
    let target = try checkedTarget(input)
    guard let client = sessionClient, requestControlAttachment(target, client: client) == attachment,
          matches(try membership()), client.acquire(target, takeover: false) else { throw RemoteChannelError.staleLink }
    return await withCheckedContinuation { answer in
      controlRequest = (target, attachment, answer)
      finishControlRequest()
    }
  }

  private func finishControlRequest() {
    guard let request = controlRequest else { return }
    let current = online && selected == request.target && welcome?.attachmentGen == request.attachment
    if current, sessionClient?.acquiring(request.target) == true { return }
    controlRequest = nil
    request.answer.resume(returning: current && sessionClient?.controls(request.target) == true)
    if current { changed() }
  }

  /// What became of the text typed in the terminal, nil without an answer.
  func sendAnyway(_ input: [String: Any]) async throws -> String? {
    guard let client = sessionClient else { throw RemoteChannelError.staleLink }
    let target = try checkedTarget(input)
    return await withCheckedContinuation { answer in
      client.sendAnyway(target) { outcome in
        switch outcome {
        case .done: answer.resume(returning: "done")
        case .setAside: answer.resume(returning: "setAside")
        case .notPossible: answer.resume(returning: "notPossible")
        case nil: answer.resume(returning: nil)
        }
      }
    }
  }

  func releaseControl(_ input: [String: Any], lease: String) throws {
    let target = try checkedTarget(input)
    guard let client = sessionClient, controlLease(target, client: client) == lease,
          matches(try membership()) else { throw RemoteChannelError.staleLink }
    guard client.release(target) else { throw RemoteChannelError.notReady }
  }

  func stopAgent(_ input: [String: Any], lease: String) async throws -> [String: Any] {
    let target = try checkedTarget(input)
    guard let client = sessionClient, controlLease(target, client: client) == lease,
          matches(try membership()) else { throw RemoteChannelError.staleLink }
    guard let id = client.stop(target) else { throw RemoteChannelError.notReady }
    return await firstAnswer(id)
  }

  /// Switching needs the lease: without it the phone asks for control first, never taking it over.
  func setModel(_ input: [String: Any], model: String) async throws -> [String: Any] {
    let target = try checkedTarget(input)
    guard let client = sessionClient, selected == target, welcome?.permissions.contains("control") == true,
          client.canSubmitModel(target, model: model), matches(try membership()) else { throw RemoteChannelError.staleLink }
    if !client.controls(target) {
      guard let attachment = requestControlAttachment(target, client: client),
            try await requestControl(input, attachment: attachment) else {
        throw PhoneAgentRequestError.refused("Another device controls this agent. Release control there, then switch models.")
      }
    }
    guard let current = sessionClient, current === client,
          let id = client.submit(target, kind: "model", text: model) else { throw RemoteChannelError.notReady }
    changed()
    return await firstAnswer(id)
  }

  private func interruptReview(_ target: AtemSessionTarget, client: AtemSessionClient) -> String? {
    guard let lease = controlLease(target, client: client), let row = client.registry[target.session_id],
          ["working", "waiting"].contains(row.activity) else { return nil }
    return "\(lease)/\(row.activity)/\(row.activity_since)"
  }

  func interrupt(_ input: [String: Any], review: String) async throws -> [String: Any] {
    let target = try checkedTarget(input)
    guard let client = sessionClient, interruptReview(target, client: client) == review,
          matches(try membership()) else { throw RemoteChannelError.staleLink }
    if let previous = lastInterrupt, previous.target == target, previous.review == review {
      return try await lookup(input, requestID: previous.request)
    }
    guard let id = client.submit(target, kind: "interrupt") else { throw RemoteChannelError.notReady }
    lastInterrupt = (target, review, id)
    changed()
    return await firstAnswer(id)
  }

  private func lookup(_ input: [String: Any], requestID: String) async throws -> [String: Any] {
    let target = try checkedTarget(input)
    guard AtemSessionWire.uuid(requestID), let item = record(requestID), item.target == target else {
      throw RemoteChannelError.invalidInput
    }
    sessionClient?.refreshReceipt(requestID, target: target)
    return await firstAnswer(requestID)
  }

  private func updateReviews(_ client: AtemSessionClient) {
    guard client.canReviewApprovals else { requests = [:]; reviewedRules = [:]; return }
    requests = client.approvals.mapValues { value in
      let enabled = client.canAnswer(value)
      if let previous = requests[value.approval_id], previous.value == value, previous.enabled == enabled { return previous }
      return Review(value: value, enabled: enabled)
    }
    var next: [AtemSessionTarget: [String: Review<AtemApprovalRule>]] = [:]
    for (session, rules) in client.approvalRules {
      guard let process = client.registry[session]?.process_gen,
            let target = client.target(sessionId: session, process: process) else { continue }
      for rule in rules {
        let previous = reviewedRules[target]?[rule.rule_id]
        let enabled = client.canRevoke(rule, target: target)
        next[target, default: [:]][rule.rule_id] = previous.flatMap { $0.value == rule && $0.enabled == enabled ? $0 : nil }
          ?? Review(value: rule, enabled: enabled)
      }
    }
    reviewedRules = next
  }

  private func present(_ rule: AtemApprovalRule) -> [String: String] {
    ["id": rule.rule_id, "label": rule.label, "scope": rule.scope]
  }

  var approvals: [[String: Any]] {
    guard online, let client = sessionClient, client.canReviewApprovals else { return [] }
    return requests.values.sorted { ($0.value.created_at, $0.value.approval_id) < ($1.value.created_at, $1.value.approval_id) }.compactMap { entry in
      let item = entry.value
      guard let target = client.target(sessionId: item.session_id, process: item.process_gen) else { return nil }
      var row: [String: Any] = ["target": presentationTarget(target), "id": item.approval_id, "reviewId": entry.id,
        "summary": item.tool, "command": item.summary, "rules": item.always_rules.map(present),
        "state": "pending", "canAnswer": entry.enabled]
      row.merge(item.ask ?? [:]) { row, _ in row }
      if let record = client.journal.snapshot.requests.last(where: { $0.target == target && $0.approvalID == item.approval_id }) {
        var receipt = result(record.requestId)
        // Flutter has its words by the code.
        if item.isAsk, record.receipt == nil, let code = record.refusal?.code, code == "stale_target" { receipt["detail"] = code }
        row["receipt"] = receipt
      }
      return row
    }
  }

  var rules: [[String: Any]] {
    guard online, let client = sessionClient, client.canReviewApprovals else { return [] }
    return reviewedRules.sorted { $0.key.session_id < $1.key.session_id }.flatMap { target, rows in
      rows.values.sorted { $0.value.rule_id < $1.value.rule_id }.map { entry in
        ["target": presentationTarget(target), "rule": present(entry.value),
         "reviewId": entry.id, "canRevoke": entry.enabled]
      }
    }
  }

  private func reviewedApproval(_ args: [String: Any], target: AtemSessionTarget) throws -> AtemApprovalRequest {
    guard let id = args["approvalId"] as? String, let entry = requests[id],
          entry.id == args["reviewId"] as? String, target.session_id == entry.value.session_id,
          target.process_gen == entry.value.process_gen else { throw RemoteChannelError.staleLink }
    return entry.value
  }

  func markApprovalSeen(_ args: [String: Any]) throws {
    guard let input = args["target"] as? [String: Any], let client = sessionClient, client.canReviewApprovals,
          matches(try membership()), let relay else { throw RemoteChannelError.staleLink }
    let approval = try reviewedApproval(args, target: checkedTarget(input))
    guard welcome?.features.contains("approval.seen") == true else { return }
    try relay.perform(.approvalSeen(session: approval.session_id, approval: approval.approval_id))
  }

  func decide(_ args: [String: Any], revoke: Bool) async throws -> [String: Any] {
    guard let input = args["target"] as? [String: Any], let client = sessionClient,
          let review = args["reviewId"] as? String, matches(try membership()) else { throw RemoteChannelError.staleLink }
    let target = try checkedTarget(input)
    let requestID: String?
    if revoke {
      guard let id = args["ruleId"] as? String, let entry = reviewedRules[target]?[id], entry.id == review else {
        throw RemoteChannelError.staleLink
      }
      requestID = client.revokeRule(entry.value, target: target)
    } else {
      let approval = try reviewedApproval(args, target: target)
      let decision: AtemApprovalAnswer.Decision
      switch args["decision"] as? String {
      case "allowOnce": decision = .allowOnce
      case "allowAlways": decision = .allowAlways
      case "deny": decision = .deny
      case "answer": decision = .answer
      default: throw RemoteChannelError.invalidInput
      }
      let answers = try (args["answers"] as? [[String: Any]])?.map(AtemAnswer.init(chosen:))
      let answer = AtemApprovalAnswer(approvalID: approval.approval_id, decision: decision, ruleID: args["ruleId"] as? String,
        message: args["message"] as? String, answers: answers)
      try AtemApprovalAnswer.validate(answer.payload)
      requestID = client.answerApproval(approval, decision: decision, ruleID: answer.ruleID, message: answer.message, answers: answers)
    }
    guard let requestID else { throw RemoteChannelError.notReady }
    return await firstAnswer(requestID)
  }

  var agents: [[String: Any]] {
    guard online, let client = sessionClient else { return [] }
    return client.registry.values.compactMap { session in
      guard session.state == "running", let target = client.target(sessionId: session.session_id, process: session.process_gen) else { return nil }
      let date = Date(timeIntervalSince1970: Double(session.activity_since) / 1000)
      let since = dates.string(from: date)
      var row: [String: Any] = ["target": presentationTarget(target),
        "name": session.cwd_label.isEmpty ? session.session_id : session.cwd_label,
        "provider": session.provider, "activity": session.activity, "lifecycle": "running",
        "updatedAt": since, "preview": "", "connected": true, "canControl": client.canReviewApprovals && session.capabilities.contains("chat-v1")
          && (client.controls(target) || client.features.contains("chat.send_acquire")),
        "chatAvailable": session.capabilities.contains("chat-v1") && welcome?.features.contains("chat.history_end") == true]
      row["model"] = session.model
      if client.features.contains("session.model") { row["models"] = session.models }
      row["signIn"] = session.sign_in
      return row
    }
  }

  /// The open chat.
  var conversation: (target: AtemSessionTarget, row: [String: Any])? {
    guard online, let selected, let client = sessionClient, let snapshot = client.activitySnapshot(selected) else { return nil }
    let messages: [[String: Any]] = snapshot.messages.compactMap { message in
      guard let id = message.messageId, let role = message.role, let date = message.createdAt?.date else { return nil }
      let parts = message.parts ?? []
      let asks = parts.compactMap(\.ask).prefix(64)
      let tools = parts.filter { ($0.kind == "tool" || $0.kind == "approval") && $0.ask == nil }.prefix(64).map {
        ["title": String(decoding: ($0.name ?? $0.tool ?? "Approval").utf8.prefix(4096), as: UTF8.self),
         "detail": String(decoding: ($0.summary ?? "").utf8.prefix(4096), as: UTF8.self)]
      }
      var row: [String: Any] = ["id": id, "role": role, "createdAt": dates.string(from: date),
        "markdown": parts.compactMap(\.markdown).joined(separator: "\n\n"), "tools": tools, "asks": Array(asks),
        "files": (message.files ?? []).map(\.presentation), "discussed": files.isDiscussed(request: message.requestId), "command": message.command == true]
      row["output"] = parts.lazy.compactMap(\.output).first
      return row
    }
    let reply = earlierPage.flatMap { client.chatPage(selected, pageID: $0) }
    let failed = snapshot.closed || snapshot.error != nil
    let hasEarlier = welcome?.features.contains("chat.history") == true && snapshot.loaded && !failed
      && snapshot.page?.end == false && !snapshot.locally_truncated && messages.count < 500 && !messages.isEmpty
    var result: [String: Any] = ["target": presentationTarget(selected), "messages": messages, "canRetryChat": failed,
      "loading": !snapshot.loaded && !snapshot.closed && snapshot.error == nil,
      "earlier": !hasEarlier ? "none" : reply?.pending == true ? "loading" : reply?.error != nil ? "failed" : "available"]
    result["sending"] = client.sending(files.messages, in: selected, snapshot)
    result["requestControlAttachment"] = requestControlAttachment(selected, client: client)
    result["controlLease"] = controlLease(selected, client: client)
    result["interruptReview"] = interruptReview(selected, client: client)
    result.merge(taskPresentation(selected)) { _, task in task }
    if failed { result["notice"] = "Could not load chat." }
    return (selected, result)
  }
}

// What Claude asks, as Flutter shows and answers it. Nil for an ordinary approval.
private func present(_ questions: [AtemQuestion]?, _ plan: String?) -> [String: Any]? {
  if let plan { return ["plan": plan] }
  guard let questions else { return nil }
  return ["questions": questions.map { question in
    ["header": question.header, "text": question.question, "several": question.multi_select,
     "options": question.options.map { ["label": $0.label, "description": $0.description] }] as [String: Any]
  }]
}

extension AtemApprovalRequest {
  var ask: [String: Any]? { present(questions, plan) }
}

extension AgentChatPart {
  /// With what became of it.
  var ask: [String: Any]? {
    guard var ask = present(questions, plan) else { return nil }
    ask["id"] = approval_id
    ask["state"] = state
    ask["note"] = note
    ask["answers"] = answers?.map { answer in
      var row: [String: Any] = ["options": answer.options]
      row["text"] = answer.text
      return row
    }
    return ask
  }

  /// What a `!` command printed.
  var output: [String: Any]? {
    guard kind == "output" else { return nil }
    var output: [String: Any] = ["text": text ?? ""]
    output["exitCode"] = exit_code
    return output
  }
}

extension AtemAnswer {
  init(chosen: [String: Any]) throws {
    guard let options = chosen["options"] as? [Int] else { throw RemoteChannelError.invalidInput }
    self.init(options: options, text: chosen["text"] as? String)
  }
}
