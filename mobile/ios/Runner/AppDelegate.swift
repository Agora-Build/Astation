import Combine
import Flutter
import LocalAuthentication
import SafariServices
import UIKit
import AstationRemote
import AtemClient

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var workspace: MobileWorkspaceBridge?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let workspace = MobileWorkspaceBridge(messenger: engineBridge.applicationRegistrar.messenger())
    self.workspace = workspace
    let screens = PhoneScreenViews { [weak workspace] in workspace?.meeting.picture(of: $0) }
    engineBridge.applicationRegistrar.register(screens, withId: "build.agora.astation/screen")
  }
}

/// Reads `--astation-open <target>` from a development launch. Flutter knows the target names.
/// This phone's name on Station and in new device-list entries: the owner's, else the real one (a release
/// build with Apple's user-assigned-device-name entitlement), else the model, such as "iPhone 16 Pro".
enum PhoneDeviceName {
  static var current: String {
    var info = utsname()
    uname(&info)
    let hardware: String = withUnsafeBytes(of: &info.machine) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    let simulated: String? = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
    let saved: String? = UserDefaults.standard.string(forKey: RemotePhoneName.defaultsKey)
    return RemotePhoneName.resolve(custom: saved, system: UIDevice.current.name, generic: UIDevice.current.model,
      machine: simulated ?? hardware)
  }
}

enum PhoneOpenTarget {
  static func requested(in arguments: [String]) -> String? {
    guard let flag = arguments.firstIndex(of: "--astation-open"), flag + 1 < arguments.count else { return nil }
    let target = arguments[flag + 1]
    let scalars = target.unicodeScalars
    guard (1...40).contains(scalars.count), scalars.allSatisfy({ ("a"..."z").contains($0) || $0 == "-" }) else { return nil }
    return target
  }
}

@MainActor
final class MobileWorkspaceBridge: NSObject, FlutterStreamHandler {
  private var contextID = UUID().uuidString
  private var revision: Int64 = 0
  private var sink: FlutterEventSink?
  private var environment: String
  private let developmentBuild: Bool
  /// The development launch's `--astation-open` screen, handed to Flutter once.
  private var openTarget: String?
  var accountLogin: MobileAccountLogin?
  private var changingServer = false
  private var notice: String?
  private weak var enrollment: PhoneEnrollmentViewController?
  private var homeApplicant: RemotePhoneEnrollment?
  private var verifierCheck: RemotePhoneVerifierCheck?
  private var verifierGeneration = UUID()
  private var integrationReview: (PortalIntegrationRecord, RemoteServiceApproval)?
  private var integrationAction: (id: Int, task: Task<Void, Never>)?
  private var homeOwner: String?
  private var pairingVisible = false
  private var homeTask: Task<Void, Never>?
  /// Reads the saved sign-in as the app starts.
  private var restoring: Task<Void, Never>?
  private var homeGeneration = UUID()
  /// Changed to end only the home link, so its next registration carries a new device name.
  private var homeLink = UUID()
  /// Hosts the running home link has authenticated (`homeSettled`).
  private var homeHosts: Set<String> = []
  /// Station's word on the account's devices, by device ID, from the last home link. Shown only.
  private var stationDevices: [String: RemoteStationDevice] = [:]
  /// Who paired each host, by the device list whose head this is.
  private var hostSigners: (head: String, by: [String: String])?
  private var custody: RemotePhoneCustody?
  private var custodySigner: (applicant: ObjectIdentifier, signer: RemoteRoutineChannelSigner)?
  /// The hosts' last shared confirmation couldn't ask the owner, so its `denied` isn't the owner's No.
  private var hostsOwnerUnavailable = false
  /// Other devices' manager requests due on this manager phone, for the account and context it polls for.
  private var managerNotices: (owner: String, context: String, notices: RemotePhoneManagerNotices)?
  /// A manager's open offer to this phone, seen at the last refresh for this account and context.
  private var managerOfferSeen: (owner: String, context: String)?
  private var managerPrompt: LAContext?
  /// The app was left, and what `linger` began then.
  private var isAway = false
  private(set) var lingering = UIBackgroundTaskIdentifier.invalid
  /// Taking the account keys by itself: the applicant in use while it runs, and whether this opening of the app
  /// already asked the owner, so a declined prompt doesn't come back until the app is opened again.
  private var managerKeys: (owner: String, applicant: RemotePhoneEnrollment)?
  private var managerKeysAsked = false
  /// How many hosts are open at once.
  private static let openHosts = 5
  /// Each host's connection, the one used longest ago first. One that ended stays for its notice.
  var agents: [PhoneAgentWorkspace] = []
  /// One for all hosts, since each save writes the whole store.
  private var agentJournal: (scope: String, journal: AtemSessionJournal)?
  /// Each host's tasks since the app started, for this context.
  private var agentTasks: [RemoteWorkHost: RemoteAgentTasks] = [:]
  /// And each host's schedules.
  private var hostSchedules: [RemoteWorkHost: PhoneSchedules] = [:]
  /// The chats' messages with files, on their way over whichever connection a host has. One for each context.
  private lazy var fileSender = newFileSender()
  private let filePicker = PhoneChatFilePicker()
  /// The files in the message boxes, by their ID.
  private var pickedFiles: [String: ChatFileDraft] = [:]
  private let fileProgress = PhoneFileProgress()
  private var comingFile: AnyCancellable?
  private var recentChatStore: PhoneRecentChats?
  private lazy var readAloud = PhoneReadAloud()
  let discussion = PhoneTalk()
  let meeting = PhoneSession()
  private var talkAsks: FlutterMethodChannel?
  private var canvasLine: PhoneCanvasLine?
  private lazy var commands = PhoneCommands { [weak self] request, asked, names in
    guard let self else { throw CancellationError() }
    return try await signCommand(request, asked, names)
  }
  private var agentApplicant: RemotePhoneEnrollment?
  private var agentGeneration = UUID()
  private var agentUpdate: Task<Void, Never>?
  /// Flutter shows a host list, for this context.
  private var hostListShown = false
  private var presence: (login: MobileAccountLogin, owner: String, genesis: String, poller: RemoteHostPresence)?

  /// False when an earlier list's state would not go: no list is then read or set up.
  private var listEraBegun = false
  private var enrollmentAvailable: Bool { listEraBegun && accountLogin?.subject != nil }

  init(messenger: FlutterBinaryMessenger) {
    #if DEBUG || ASTATION_DEV_PHONE_MANAGER
    developmentBuild = true
    environment = UserDefaults.standard.string(forKey: "mobile.environment") ?? "development"
    openTarget = PhoneOpenTarget.requested(in: ProcessInfo.processInfo.arguments)
    #else
    developmentBuild = false
    environment = "production"
    #endif
    super.init()
    // Before anything reads what is stored of a device list. A locked phone can't tell what is there.
    if UIApplication.shared.isProtectedDataAvailable, (try? RemotePhoneFreshStart.app().run()) != nil { listEraBegun = true }
    else { notice = "Astation could not finish updating. Close it, then open it again." }
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(leaveFront), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(forgetManagerKeysAnswer), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(phoneLocks), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(show), name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    center.addObserver(self, selector: #selector(comeBack), name: UIApplication.didBecomeActiveNotification, object: nil)
    discussion.ended = { [weak self] in
      self?.agents.forEach { $0.leaveDiscussedChats() }
      self?.linger()
      self?.updatePresencePolling()
    }
    discussion.opensChat = { [weak self] target, allowed in
      try await self?.talkAsks?.asked("open", ["target": target, "allowed": allowed]) as? [String: String]
    }
    discussion.makesChat = { [weak self] target, about in
      guard let self else { throw AgentTalkChat.Refused() }
      return try discussed(target, about)
    }
    let station = savedStation(for: environment)
    do {
      let login = try MobileAccountLogin(development: environment == "development", station: station)
      confirmCredentialChanges(login)
      accountLogin = login
    } catch { notice = "Choose a valid registered Station to sign in." }
    uniffiEnsureAtemClientFfiInitialized()
    let methods = FlutterMethodChannel(name: "build.agora.astation/mobile.v1", binaryMessenger: messenger)
    methods.setMethodCallHandler { [weak self] call, reply in self?.handle(call, reply: reply) }
    FlutterEventChannel(name: "build.agora.astation/workspace.v1", binaryMessenger: messenger).setStreamHandler(self)
    FlutterEventChannel(name: "build.agora.astation/files.v1", binaryMessenger: messenger).setStreamHandler(fileProgress)
    FlutterEventChannel(name: "build.agora.astation/talk.v1", binaryMessenger: messenger).setStreamHandler(discussion)
    FlutterEventChannel(name: "build.agora.astation/session.v1", binaryMessenger: messenger).setStreamHandler(meeting)
    talkAsks = FlutterMethodChannel(name: "build.agora.astation/talk-asks.v1", binaryMessenger: messenger)
    canvasLine = PhoneCanvasLine(messenger)
    FlutterEventChannel(name: "build.agora.astation/commands.v1", binaryMessenger: messenger).setStreamHandler(commands)
    Task.detached {
      PhoneChatFileCopies.removeLeftovers()
      ChatPictures.removeOld()
    }
    restoring = Task { [weak self] in
      guard let self, let login = self.accountLogin else { return }
      let failure: Error?
      do { try await login.restore(); failure = nil } catch { failure = error }
      guard self.accountLogin === login else { return }
      self.restored(failure)
      // Not here: Flutter waits for this task before it shows anything.
      guard failure as? AccountLoginError == .unavailable else { return }
      Task { [weak self] in
        let failure: Error?
        do {
          guard try await onceReached(wanted: { self?.accountLogin === login && login.subject == nil }, free: { !login.authorizing },
            restore: login.restore) else { return }
          failure = nil
        } catch { failure = error }
        if let self, self.accountLogin === login, !login.authorizing { self.restored(failure) }
      }
    }
  }

  private func restored(_ failure: Error?) {
    notice = failure?.localizedDescription
    publish(reset: true)
  }

  private func savedStation(for environment: String) -> String {
    UserDefaults.standard.string(forKey: "mobile.station." + environment)
      ?? MobileAccountLogin.builtInStation(development: environment == "development")
  }

  private func selectServer(environment selected: String, station: String, reply: @escaping FlutterResult) {
    let development = selected == "development"
    let next: MobileAccountLogin
    do { next = try MobileAccountLogin(development: development, station: station) }
    catch {
      reply(FlutterError(code: "invalid_station", message: "Enter the registered HTTPS Station origin.", details: nil))
      return
    }
    if selected == environment && station == accountLogin?.configuration.resource { reply(nil); return }
    confirmCredentialChanges(next)
    changingServer = true
    suspendHome()
    enrollment?.accountChanged()
    Task {
      defer { changingServer = false }
      do {
        await discussion.finish(within: .seconds(3))
        await meeting.accountLeaves()
        try await accountLogin?.signOut()
        // A previously selected destination may still have a saved grant. Require fresh consent.
        try await next.signOut()
        ChatPictures.removeOriginals()
        let defaults = UserDefaults.standard
        if station == MobileAccountLogin.builtInStation(development: development) {
          defaults.removeObject(forKey: "mobile.station." + selected)
        } else { defaults.set(station, forKey: "mobile.station." + selected) }
        defaults.set(selected, forKey: "mobile.environment")
        environment = selected
        accountLogin = next
        notice = nil
        publish(reset: true)
        reply(nil)
      } catch {
        notice = error.localizedDescription
        publish(reset: true)
        reply(FlutterError(code: "account_error", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func chatStore(login: MobileAccountLogin, owner: String, log: MembershipLog, device: String) throws -> PhoneRecentChats {
    let scope = PhoneRecentChats.scope(issuer: login.configuration.issuer, owner: owner,
      station: login.configuration.resource, log: log, device: device)
    if let recentChatStore, recentChatStore.scope == scope { return recentChatStore }
    recentChatStore = nil
    let store = try PhoneRecentChats(scope: scope)
    recentChatStore = store
    return store
  }

  private func snapshot() -> [String: Any] {
    var access = "notEnrolled"
    var canPair = false
    var canInvite = false
    var canRequestManager = false
    var managerRequestApproved = false
    var managerSetup: String?
    var canExportKit = false
    var setupUnfinished = false
    var localDeviceID = ""
    var deviceListGenesis: String?
    var deviceListHead: String?
    var trustedDevices: [[String: Any]]?
    var keyStatus: RemoteKeyStatus?
    var recoveryKeyStale = false
    var hosts: [[String: Any]] = []
    var savedChats: [[String: Any]] = []
    var recoveries: [[String: Any]] = []
    var managerRequests: [[String: Any]] = []
    var managerOffer: [String: Any]?
    var managerOfferReceived = false
    var live: [PhoneAgentWorkspace] = []
    var chats: [[String: Any]] = []
    var present: RemoteHostPresence?
    var status = notice
    if enrollmentAvailable, let login = accountLogin, let owner = login.subject {
      do {
        // The presented applicant already holds the protected store lock.
        let applicant = activeApplicant(owner)
        let state = try applicant?.setupState() ?? RemotePhoneEnrollment.setupState(
          issuer: login.configuration.issuer, owner: owner, station: login.configuration.resource)
        access = state.rawValue
        if state == .enrolled {
          let device = try applicant ?? login.phoneEnrollment()
          localDeviceID = device.deviceID
          canPair = try device.canPairHost()
          canInvite = try device.canInviteDevice()
          trustedDevices = try device.trustedDevices()?.map {
            var row: [String: Any] = ["genesis": $0.genesis, "head": $0.head, "device": $0.device, "roles": $0.roles]
            let said = stationDevices[$0.device]
            row["name"] = said?.name
            row["online"] = said?.online
            row["lastSeen"] = said?.lastSeen
            return row
          }
          recoveries = try device.recoveryRequests().map {
            ["genesis": $0.genesis, "head": $0.head, "target": $0.target, "device": $0.device, "roles": $0.roles]
          }
          if trustedDevices != nil, let polled = managerNotices, polled.owner == owner, polled.context == contextID {
            managerRequests = polled.notices.due.filter {
              $0.manager == localDeviceID && $0.station == login.configuration.resource
            }.prefix(32).map { ["id": $0.id, "name": $0.name, "device": $0.target, "expires": Int($0.expires)] }
          }
          if trustedDevices != nil, let open = try? device.openManagerOffer() {
            managerOffer = ["device": open.device, "expires": Int(open.expires), "accepted": open.accepted]
          }
          let membership = try device.localMembership()
          if trustedDevices != nil {
            keyStatus = device.keyStatus()
            recoveryKeyStale = RemoteKeyRotation.recoveryKeyStale(
              shown: EncryptionRecoveryShown.kid(account: membership.accountId()), current: device.currentKeyID())
          }
          canExportKit = try device.canExportRecoveryKit(in: membership)
          setupUnfinished = (try? device.setupUnfinished(in: membership)) == true
          switch try? device.managerActivation(in: membership) {
          case .waitingForHandoff?: managerSetup = "waitingForHandoff"
          case .staleHandoff?: managerSetup = "staleHandoff"
          case .ready?: managerSetup = "ready"
          case .notManager?, nil: managerSetup = nil
          }
          if let member = membership.member(deviceId: localDeviceID) {
            canRequestManager = membership.frozen() == nil && member.kind == "native" && member.status == .active && !member.roles.contains("manage")
            if canRequestManager {
              managerRequestApproved = (try? device.managerRequestApproved(in: membership)) == true
              managerOfferReceived = managerOfferSeen.map { $0.owner == owner && $0.context == contextID } == true
            }
          }
          deviceListGenesis = membership.genesisHash()
          deviceListHead = membership.head().hash
          for workspace in agents where workspace.owner == owner && !workspace.matches(membership) { closeAgents(workspace) }
          present = hostPresence(login: login, owner: owner, genesis: membership.genesisHash())
          let roster = try RemotePhoneEnrollment.hosts(in: membership)
          let head = membership.head().hash
          if hostSigners?.head != head { hostSigners = (head, HostPairing.signers(entries: membership.entries())) }
          let hostNames = HostNameCache()
          live = roster.compactMap { host in agents.first { $0.owner == owner && $0.host == host } }
          let open = live.compactMap(\.conversation)
          chats = open.map(\.row) + fileSender.messages.filter { message in
            !open.contains { $0.target == message.target } && roster.contains(message.target.host)
          }.waitingChats(owner: owner) { target in live.contains { $0.host == target.host && $0.online } }
          let permissions = live.compactMap(\.welcome?.permissions)
          if !permissions.isEmpty { access = permissions.contains { $0.contains("control") } ? "control" : "view" }
          hosts = roster.map { host in
            let session = live.first { $0.host == host }
            if let welcome = session?.welcome { hostNames.remember(welcome.displayName, for: host.atem_device_id) }
            var row: [String: Any] = ["id": host.atem_device_id, "name": host.atem_device_id,
              "platform": "Atem host", "trustGeneration": host.host_trust_gen]
            // No status until Station first answers; with no poller, no host is present.
            if let status = RemoteHostStatus(open: session?.online == true, opening: session?.connecting == true,
              failed: session?.failed == true, present: present.map { $0.present(host.atem_device_id) } ?? false) {
              row["status"] = status.rawValue
            }
            if let name = hostNames.name(for: host.atem_device_id) { row["hostName"] = name }
            if let signer = hostSigners?.by[host.atem_device_id] {
              row["pairedOn"] = signer == localDeviceID ? "this phone" : stationDevices[signer]?.name
            }
            row["machineProof"] = membership.host(hostId: host.atem_device_id)?.machine?.kind
            row["schedules"] = hostSchedules[host]?.rows
            row["schedulesRead"] = hostSchedules[host]?.isRead == true
            row["canSchedule"] = session?.canSchedule == true
            if let live = session {
              if live.online {
                row["attachment"] = live.welcome?.attachmentGen
                row["activityChanges"] = live.activityChanges
                row["load"] = live.load?.presentation
                row["workspaceLaunchAvailable"] = live.supportsWorkspaces
                row["lastLaunch"] = live.lastLaunch
              }
              row["connectionNotice"] = live.notice
              row["profileNotice"] = live.profileNotice
              row["profileReconnectRequired"] = live.profileReconnectRequired
            }
            return row
          }
          // Not only while active: the chats would leave the list during Face ID.
          if UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable,
             let store = try? chatStore(login: login, owner: owner, log: membership, device: localDeviceID) {
            let online = Dictionary(live.filter(\.online).map { ($0.host.atem_device_id, $0.recentChats) }) { first, _ in first }
            let current = PhoneRecentChats.current(store.entries, online: online).filter { chat in
              chat.target.account_id == membership.accountId() &&
                membership.host(hostId: chat.target.atem_device_id)?.hostTrustGen == chat.target.host_trust_gen
            }
            savedChats = current.map { $0.presentation(owner: owner) }
            do { try store.save(current) } catch { recentChatStore = nil }
          }
        } else if !agents.isEmpty { disconnectAgents() }
      } catch {
        disconnectAgents()
        live = []
        chats = []
        present = nil
        access = "unavailable"
        if error as? RemoteDeviceEnrollmentError == .removed {
          access = "revoked"
          stopRemovedDevice()
        }
        canRequestManager = false
        canExportKit = false
        setupUnfinished = false
        recoveries = []
        managerRequests = []
        managerOffer = nil
        managerOfferReceived = false
        localDeviceID = ""
        deviceListGenesis = nil
        deviceListHead = nil
        trustedDevices = nil
        status = access == "revoked" ? nil : error.localizedDescription
      }
    }
    if present == nil, let presence {
      presence.poller.stop()
      self.presence = nil
    }
    if status == nil && access == "notEnrolled" { status = "Verify this device before connecting to your agents." }
    let base: [String: Any] = ["bridgeVersion": 1, "context": contextID, "revision": revision,
     "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? NSNull(),
     "groupsFolded": UserDefaults.standard.bool(forKey: "mobile.groupsFolded"),
     "environment": environment, "station": accountLogin?.configuration.resource ?? savedStation(for: environment),
     "canChangeEnvironment": developmentBuild,
     "account": accountLogin?.subject.map { subject -> [String: Any] in
       var account: [String: Any] = ["id": subject]
       account["name"] = accountLogin?.profile?.name
       account["picture"] = accountLogin?.profile?.picture
       return account
     } as Any? ?? NSNull(),
     "access": access,
     "deviceName": PhoneDeviceName.current, "deviceId": localDeviceID, "deviceListGenesis": deviceListGenesis as Any? ?? NSNull(),
     "deviceListHead": deviceListHead as Any? ?? NSNull(),
     "loginAvailable": accountLogin != nil,
     "enrollmentAvailable": enrollmentAvailable, "hostPairingAvailable": canPair,
     "nativeScreen": enrollment != nil,
     "managerRequestAvailable": canRequestManager, "managerRequestApproved": managerRequestApproved,
     "managerOffer": managerOffer as Any? ?? NSNull(), "managerOfferReceived": managerOfferReceived,
     "managerSetup": managerSetup as Any? ?? NSNull(), "setupUnfinished": setupUnfinished,
     "integrationReviewAvailable": trustedDevices != nil,
     "recoveryKitAvailable": canExportKit,
     "deviceInvitationAvailable": canInvite, "managesDeviceList": trustedDevices != nil, "trustedDevices": trustedDevices ?? [],
     "keyStatus": keyStatus?.presentation as Any? ?? NSNull(), "recoveryKeyStale": recoveryKeyStale,
     "hosts": hosts, "agents": live.flatMap(\.agents), "approvals": live.flatMap(\.approvals), "profiles": live.flatMap(\.profiles),
     "recoveryRequests": recoveries,
     "managerRequests": managerRequests,
     "savedChats": savedChats,
     "conversations": chats, "rules": live.flatMap(\.rules),
     "notice": status as Any? ?? NSNull()]
    return base.merging(custodyPresentation()) { $1 }
  }

  /// Station's host presence for this sign-in's list, kept across snapshots while the list stays the same.
  private func hostPresence(login: MobileAccountLogin, owner: String, genesis: String) -> RemoteHostPresence? {
    if let presence, presence.login === login, presence.owner == owner, presence.genesis == genesis {
      updatePresencePolling()
      return presence.poller
    }
    presence?.poller.stop()
    presence = nil
    guard let poller = try? login.hostPresence(genesis: genesis, copied: { [weak self] hosts in
      guard let self, let custody, custodyApplicant() != nil else { return }
      Task { await custody.secondCopies(hosts, genesis: genesis) }
    }, changed: { [weak self] in self?.show() }) else { return nil }
    presence = (login, owner, genesis, poller)
    updatePresencePolling()
    return poller
  }

  /// Polls only while Flutter needs it and Astation is in use, with no native screen over it.
  private func updatePresencePolling() {
    guard let poller = presence?.poller else { return }
    if hostListShown, enrollment == nil, !pairingVisible, !changingServer, accountLogin?.authorizing != true,
       inUse, UIApplication.shared.isProtectedDataAvailable {
      poller.start()
    } else { poller.stop() }
  }

  private func custodyPresentation() -> [String: Any] {
    guard let custody, custodyApplicant() != nil else { return ["lockRevision": 0, "hostRemovals": [], "custodyNotices": []] }
    return custody.presentation()
  }

  private func publish(reset: Bool = false) {
    if reset || (homeOwner != nil && homeOwner != accountLogin?.subject) {
      suspendHome()
      discussion.end()
      meeting.accountLeft()
      commands.forget()
      homeApplicant = nil
      homeOwner = nil
      stationDevices = [:]
      custodySigner = nil
      custody?.reset()
      contextID = UUID().uuidString
      agentTasks = [:]
      hostSchedules = [:]
      dropFiles(Array(pickedFiles.keys))
      fileSender.clear()
      fileSender = newFileSender()
      hostListShown = false
    }
    resumeHome()
    show()
  }

  /// A locked phone can't read what a snapshot is made of. What came meanwhile shows once it can.
  @objc private func show() {
    guard !isAway || !PhoneLock.isLocked() else { return }
    revision += 1
    sink?(snapshot())
  }

  /// In front, or left with a discussion running, which goes on needing the agents.
  private var inUse: Bool { UIApplication.shared.applicationState != .background || discussion.isRunning }

  /// The owner's Face ID ends too: the next connection asks again.
  private func suspendHome() {
    accountLogin?.channelConfirmation.end()
    pauseHome()
    closeLinks()
  }

  /// The owner's Face ID counts for longer than the links stay.
  @objc private func leaveFront() {
    isAway = true
    accountLogin?.channelConfirmation.left()
    pauseHome()
    discussion.appLeft()
    linger()
  }

  /// The links stay up while a discussion runs, then for as long as iOS lets the app run, about half a minute, so a
  /// quick look at another app interrupts nothing.
  private func linger() {
    guard isAway, !discussion.isRunning, lingering == .invalid, !agents.isEmpty || homeTask != nil else { return }
    lingering = UIApplication.shared.beginBackgroundTask(withName: "Hosts") { [weak self] in self?.closeLinks() }
    if lingering == .invalid { closeLinks() }
  }

  @objc private func phoneLocks() { if !discussion.isRunning { closeLinks() } }

  @objc private func comeBack() {
    isAway = false
    stopLingering()
    accountLogin?.channelConfirmation.cameBack()
    resumeHome()
  }

  private func stopLingering() {
    guard lingering != .invalid else { return }
    UIApplication.shared.endBackgroundTask(lingering)
    lingering = .invalid
  }

  private func pauseHome() {
    recentChatStore = nil
    integrationReview = nil
    integrationAction?.task.cancel()
    integrationAction = nil
    verifierGeneration = UUID()
    verifierCheck = nil
    custody?.stopPolling()
    custodySigner = nil
    managerPrompt?.invalidate()
    managerPrompt = nil
    managerNotices?.notices.stop()
    presence?.poller.stop()
  }

  private func closeLinks() {
    if !agents.isEmpty {
      disconnectAgents()
      show()
    }
    homeGeneration = UUID()
    homeHosts = []
    homeTask?.cancel()
    homeTask = nil
    stopLingering()
  }

  /// Removed from the verified list: stop reaching hosts and custody until set up again as a new device.
  /// `resumeHome` won't start them again while the phone stays removed.
  private func stopRemovedDevice() {
    homeTask?.cancel()
    homeTask = nil
    custody?.stopPolling()
    disconnectAgents()
  }

  @objc private func resumeHome() {
    defer { resumeManagerNotices(); updatePresencePolling() }
    guard !changingServer, homeTask == nil, !pairingVisible, enrollmentAvailable,
          UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
          let login = accountLogin, !login.authorizing, let owner = login.subject else { return }
    do {
      let applicant: RemotePhoneEnrollment
      if homeOwner == owner, let homeApplicant { applicant = homeApplicant }
      else {
        if let existing = activeApplicant(owner) { applicant = existing }
        else {
          guard try RemotePhoneEnrollment.setupState(issuer: login.configuration.issuer, owner: owner,
            station: login.configuration.resource) == .enrolled else { return }
          applicant = try login.phoneEnrollment()
        }
        guard !applicant.wasRemoved(), try applicant.hasEnrollmentCheckpoint(), try applicant.hasManagerSetup() else { return }
        homeApplicant = applicant
        homeOwner = owner
      }
      guard !applicant.wasRemoved() else { return }
      let generation = homeGeneration, link = homeLink
      let current = { [weak self, weak login] in
        guard let self, let login else { return false }
        return self.homeGeneration == generation && self.homeLink == link && self.accountLogin === login
          && login.subject == owner && UIApplication.shared.isProtectedDataAvailable
      }
      let custody = self.custody ?? makeCustody()
      applicant.custody = custody
      homeTask = Task { [weak self] in
        defer { if self?.homeGeneration == generation, self?.homeLink == link { self?.homeTask = nil } }
        var delay = 1
        // Not again behind another app: hosts end their agents' channels as a new home link greets them, and a
        // discussion needs those.
        while current() && !Task.isCancelled && self?.isAway != true {
          let start = ProcessInfo.processInfo.systemUptime
          // A new home link challenges every host again.
          self?.homeHosts = []
          do {
            try await applicant.serveHome(label: PhoneDeviceName.current, current: current, accountDevices: { devices in
              guard current(), self?.stationDevices != devices else { return }
              self?.stationDevices = devices
              self?.publish()
            }, hostAuthenticated: { [weak self] host in
              if current() { self?.homeHosts.insert(host) }
            })
          } catch {
            guard current(), !Task.isCancelled else { return }
            if let reason = error as? RemoteDeviceEnrollmentError, [.wrongContext, .removed].contains(reason) {
              if reason == .removed { self?.stopRemovedDevice(); self?.publish() }
              return
            }
            // The list stays held at a change this build doesn't know until the app is updated.
            if error as? RemoteRecoveryError == .appNeedsUpdate {
              self?.notice = error.localizedDescription
              self?.publish()
              return
            }
          }
          guard current(), !Task.isCancelled else { return }
          if ProcessInfo.processInfo.systemUptime - start > 30 { delay = 1 }
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
          delay = min(delay * 2, 30)
        }
      }
      custody.startPolling()
    } catch { notice = error.localizedDescription }
  }

  /// Polls other devices' manager requests while Astation is in front on a manager phone. Notices are in-app only:
  /// Home shows a card per due request. Polling uses an applicant that already holds the protected store, never a
  /// new one, so it can't lock the owner out of their own actions.
  private func resumeManagerNotices() {
    guard !changingServer, !pairingVisible, enrollmentAvailable, UIApplication.shared.applicationState == .active,
          UIApplication.shared.isProtectedDataAvailable, let login = accountLogin, !login.authorizing,
          let owner = login.subject, let applicant = activeApplicant(owner),
          (try? applicant.trustedDevices()) != nil else {
      managerNotices?.notices.stop()
      return
    }
    if let polled = managerNotices, polled.owner == owner, polled.context == contextID {
      polled.notices.start()
      return
    }
    managerNotices?.notices.stop()
    let context = contextID
    let current = { [weak self, weak login] () -> Bool in
      guard let self, let login else { return false }
      return self.contextID == context && self.accountLogin === login && login.subject == owner
        && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
    }
    let notices = RemotePhoneManagerNotices(read: { [weak self] in
      guard let self, current(), let applicant = self.activeApplicant(owner) else { throw AccountLoginError.changed }
      return try await applicant.managerRequestNotices(current: current)
    }, changed: { [weak self] in self?.show() })
    managerNotices = (owner, context, notices)
    notices.start()
  }

  /// The applicant whose home link is up: the phone answers unlocks only for the signed-in owner.
  private func custodyApplicant() -> RemotePhoneEnrollment? {
    guard enrollmentAvailable, let owner = accountLogin?.subject, homeOwner == owner else { return nil }
    return homeApplicant
  }

  private func makeCustody() -> RemotePhoneCustody {
    let made = RemotePhoneCustody(environment: .init(
      scope: { [weak self] in self?.custodyApplicant()?.custodyScope() },
      log: { [weak self] in try Self.custodyApplicant(self).custodyMembership() },
      refreshLog: { [weak self] in
        let applicant = try Self.custodyApplicant(self), generation = self?.homeGeneration
        return try await applicant.refreshCustodyMembership(current: { [weak self] in self?.homeGeneration == generation })
      },
      station: { [weak self] _ in try Self.custodyApplicant(self).custodyStation() },
      keys: { [weak self] _ in try Self.custodyApplicant(self).custodyKeys() },
      store: { scope in
        let store = try RemoteRecoveryStore(custodyAccountID: scope.account, genesisHash: scope.genesis, deviceID: scope.device)
        return (store.read, store.write)
      },
      sendLink: { [weak self] link, unlockID, body in
        self?.custodyApplicant()?.sendCustodyAnswer(link: link, unlockID: unlockID, body: body) ?? false
      },
      connect: { [weak self] host, events in
        let applicant = try Self.custodyApplicant(self)
        guard let self else { throw RemoteDeviceEnrollmentError.wrongContext }
        let generation = homeGeneration
        let current = { [weak self] in
          self?.homeGeneration == generation && UIApplication.shared.applicationState != .background
            && UIApplication.shared.isProtectedDataAvailable
        }
        do {
          return try await applicant.openUnlockChannel(host: host, signer: custodySigner(applicant), current: current,
            observe: events)
        } catch RemoteOwnerAuthenticationError.denied where hostsOwnerUnavailable {
          throw RemoteOwnerAuthenticationError.notForeground
        }
      },
      connectQuietly: { [weak self] host, events in
        let applicant = try Self.custodyApplicant(self)
        guard let self else { throw RemoteDeviceEnrollmentError.wrongContext }
        let generation = homeGeneration
        // A key need is silent: only under a live routine confirmation, never a prompt.
        return try await applicant.openUnlockChannel(host: host, signer: custodySigner(applicant), current: { [weak self] in
          self?.homeGeneration == generation && UIApplication.shared.applicationState == .active
            && UIApplication.shared.isProtectedDataAvailable
        }, quietly: true, observe: events)
      },
      connectForUnlock: { [weak self] host, events in
        let applicant = try Self.custodyApplicant(self)
        guard let self else { throw RemoteDeviceEnrollmentError.wrongContext }
        let generation = homeGeneration
        return try await applicant.openForUnlock(host: host, signer: custodySigner(applicant), current: { [weak self] in
          self?.homeGeneration == generation && UIApplication.shared.applicationState == .active
            && UIApplication.shared.isProtectedDataAvailable
        }, observe: events)
      },
      accountKeys: { [weak self] scope in try Self.custodyApplicant(self).custodyAccountKeys(scope) },
      keyBook: { [weak self] scope in try Self.custodyApplicant(self).custodyKeyBook(scope) },
      keySigner: { [weak self] scope in try Self.custodyApplicant(self).custodyKeySigner(scope) },
      keyStation: { [weak self] _ in try Self.custodyApplicant(self).custodyKeyStation() },
      reseal: { [weak self] scope, log, kid, retired, count in
        try await Self.custodyApplicant(self).custodyReseal(scope, in: log, under: kid, retired: retired, deleting: count)
      },
      rotateIfDue: { [weak self] in
        guard let self, let applicant = custodyApplicant() else { return }
        let generation = homeGeneration
        applicant.rotateKeyIfDue(current: { [weak self] in
          self?.homeGeneration == generation && UIApplication.shared.isProtectedDataAvailable
        })
      },
      hostName: { [weak self] host in
        guard let welcome = self?.connection(host)?.welcome else { return HostNameCache().name(for: host) }
        return welcome.displayName
      },
      bridge: { [weak self] log in try Self.custodyApplicant(self).custodyBridge(in: log) },
      bridgeTaken: { [weak self] log in try Self.custodyApplicant(self).custodyBridgeTaken(in: log) },
      authenticate: { [weak self] reason in
        guard let self else { return false }
        let generation = homeGeneration
        return await confirmManagerAction(reason, current: { [weak self] in self?.homeGeneration == generation })
      },
      releaseOldKey: { [weak self] host, stale in await self?.confirmOldKey(host, stale) ?? false },
      inFront: { UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable },
      sendLock: { [weak self] host, lock in
        self?.connection(host)?.sendHostLock(lock)
      },
      requests: .init(
        items: { [weak self] host in self?.connection(host)?.requestItems },
        agents: { [weak self] host in self?.connection(host)?.sessionAgents },
        store: { [weak self] in RemoteCredentialStore(try Self.custodyApplicant(self).credentials()) },
        connections: { [weak self] in try await Self.agoraPage(self).connections },
        key: { [weak self] id in try await Self.agoraPage(self).key(id) }),
      revoke: { [weak self] host, trust in
        let applicant = try Self.custodyApplicant(self), generation = self?.homeGeneration
        let current = { [weak self] in self?.homeGeneration == generation }
        let credentials = RemotePhoneCredentialFollow(current: current)
        let removed = try await applicant.revokeHost(host, generation: trust, current: current, credentials: credentials, confirm: { [weak self] in
          guard let self else { return false }
          return await confirmManagerAction(removeQuestion(host), current: current)
        })
        // The custodian publishes once this ends.
        if credentials.missed { self?.notice = "The host was removed. " + RemotePhoneCredentialFollow.unchanged }
        return removed
      },
      pendingRemoval: { [weak self] in self?.custodyApplicant()?.pendingHostRemoval() },
      cancelRemoval: { [weak self] host in try Self.custodyApplicant(self).cancelHostRemoval(host) },
      changed: { [weak self] in self?.show() },
      taskHinted: { [weak self] hint in self?.connection(hint.host.atem_device_id)?.taskHinted(hint) }))
    custody = made
    return made
  }

  private static func custodyApplicant(_ bridge: MobileWorkspaceBridge?) throws -> RemotePhoneEnrollment {
    guard let applicant = bridge?.custodyApplicant() else { throw RemoteDeviceEnrollmentError.wrongContext }
    return applicant
  }

  /// Agora Console through Agora.Build's Portal.
  private static func agoraPage(_ bridge: MobileWorkspaceBridge?) async throws -> RemotePhoneConnectionPage {
    guard let login = bridge?.accountLogin, let owner = login.subject else { throw AccountLoginError.changed }
    return try await RemotePhoneConnectionPage(login.agoraPortal(for: owner))
  }

  /// The owner's check during one thing they asked for: one that opened a channel for it covers the rest of it too.
  @MainActor
  private final class OwnerCheck {
    @TaskLocal static var running: OwnerCheck?
    /// The page's words, for a channel opened for it.
    let reason: String?
    private var confirmed: ContinuousClock.Instant?
    init(reason: String?) { self.reason = reason }
    var covers: Bool { confirmed.map { ContinuousClock.now - $0 < .seconds(25) } ?? false }
    func allowed() { confirmed = .now }
  }

  /// Only the alert's buttons hold it, so an alert that goes without a choice answers no.
  private final class AlertAnswer {
    private var answer: CheckedContinuation<Bool, Never>?
    init(_ answer: CheckedContinuation<Bool, Never>) { self.answer = answer }
    func give(_ yes: Bool) {
      answer?.resume(returning: yes)
      answer = nil
    }
    deinit { answer?.resume(returning: false) }
  }

  /// The separate confirmation of a key copy older than 7 days, after the owner's check.
  private func confirmOldKey(_ host: String, _ stale: UnlockStaleKey) async -> Bool {
    let generation = homeGeneration, deadline = ContinuousClock.now + .seconds(2)
    // The app is in front again a moment after the system's own check goes.
    while foregroundPresenter() == nil, homeGeneration == generation, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    guard homeGeneration == generation, let presenter = foregroundPresenter() else { return false }
    let released = await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: "Unlock \(host)?", message: stale.text, preferredStyle: .alert)
      let answer = AlertAnswer(continuation)
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer.give(false) })
      alert.addAction(UIAlertAction(title: "Release Old Key", style: .default) { _ in answer.give(true) })
      presenter.present(alert, animated: true)
    }
    return released && homeGeneration == generation
  }

  /// A host's lock, on its page.
  private func hostLock(_ method: String, _ args: [String: Any], reply: @escaping FlutterResult) {
    guard args["context"] as? String == contextID, let owner = accountLogin?.subject, args["account"] as? String == owner,
          let custody, let applicant = custodyApplicant(), (try? applicant.trustedDevices()) != nil,
          let host = args["host"] as? String, let log = try? applicant.localMembership(), log.host(hostId: host) != nil,
          UIApplication.shared.applicationState != .background, UIApplication.shared.isProtectedDataAvailable else {
      reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
    }
    let generation = homeGeneration
    Task {
      do {
        switch method {
        case "hostLock": reply(try await custody.hostLock(host)); return
        // End Now is a lock by hand: no call ends one session's unlock alone.
        case "lockHost", "endHostSessions": try await custody.lockHost(host)
        case "unlockHost":
          guard let reason = args["reason"] as? String else { throw RemoteChannelError.invalidInput }
          try await OwnerCheck.$running.withValue(OwnerCheck(reason: reason)) {
            try await custody.unlockHost(host, session: args["session"] as? String, reason: reason)
          }
        case "denyHostUnlock": try await custody.denyHostUnlock(host, args["request"] as? String ?? "")
        default:
          try await custody.setAutomaticUnlock(host, args["on"] as? Bool == true) { [weak self] in
            guard let self, let reason = args["reason"] as? String else { return false }
            return await confirmManagerAction(reason, current: { [weak self] in self?.homeGeneration == generation })
          }
        }
        reply(nil)
      } catch {
        let refused = error as? RemotePhoneCustody.LockRefused
        reply(FlutterError(code: refused?.rawValue ?? "lock_unchanged",
          message: refused?.errorDescription ?? "The lock wasn’t changed. Try again.", details: nil))
      }
    }
  }

  /// What agents ask the owner for, the owner's answers, and what agents have for one session.
  private func agentRequests(_ method: String, _ args: [String: Any], reply: @escaping FlutterResult) {
    guard args["context"] as? String == contextID, let login = accountLogin, let owner = login.subject,
          args["account"] as? String == owner, let custody, let applicant = custodyApplicant(),
          (try? applicant.trustedDevices()) != nil, UIApplication.shared.applicationState != .background,
          UIApplication.shared.isProtectedDataAvailable else {
      reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
    }
    let epoch = contextID
    let current = { [weak self, weak login] () -> Bool in
      guard let self, let login else { return false }
      return self.contextID == epoch && self.accountLogin === login && login.subject == owner
        && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
    }
    let id = ((args["request"] ?? args["access"]) as? [String: Any])?["id"] as? String ?? ""
    Task {
      do {
        let answer: Any? = try await OwnerCheck.$running.withValue(OwnerCheck(reason: args["reason"] as? String)) {
          switch method {
          case "agentRequests": return ["requests": custody.agentRequests]
          case "answerAgentRequest":
            guard let answer = args["answer"] as? String else { throw RemoteChannelError.invalidInput }
            // A denial needs no credentials.
            guard answer != "denied" else { return try await custody.answerAgentRequest(id, answer) }
            return try await applicant.withCredentials(current: current) { _ in try await custody.answerAgentRequest(id, answer) }
          case "replyToAgentRequest":
            guard let text = args["text"] as? String else { throw RemoteChannelError.invalidInput }
            try await custody.replyToAgentRequest(id, text)
          case "sessionAccesses":
            return ["accesses": try await applicant.withCredentials(current: current) { _ in try await custody.sessionAccesses() }]
          default:
            try await applicant.withCredentials(current: current) { _ in try await custody.removeSessionAccess(id) }
          }
          return nil
        }
        guard current() else { throw AccountLoginError.changed }
        reply(answer)
      } catch {
        let failure = RemotePhoneCustody.requestFailure(error, replying: method == "replyToAgentRequest")
        reply(FlutterError(code: failure.code, message: failure.message, details: nil))
      }
    }
  }

  /// A page of a group's Activity, or a decision on one of its items, on a host whose agents this phone isn't showing:
  /// over a channel the owner confirms, as an agent's request opens one.
  private func otherHostActivity(_ method: String, _ args: [String: Any], reply: @escaping FlutterResult) {
    func failed(_ error: Error) {
      let failure = RemotePhoneCustody.activityFailure(error)
      reply(FlutterError(code: failure.code, message: failure.message, details: nil))
    }
    guard let custody, let applicant = custodyApplicant(), (try? applicant.trustedDevices()) != nil,
          let host = args["host"] as? String, (try? applicant.localMembership())?.host(hostId: host) != nil else {
      failed(RemoteHostReadError.unavailable); return
    }
    Task {
      do {
        let answer: Any? = try await OwnerCheck.$running.withValue(OwnerCheck(reason: "Read this group's activity")) {
          if method == "groupActivity" {
            guard let group = args["group"] as? String, let after = PhoneAgentWorkspace.counter(args["after"]) else {
              throw RemoteHostReadError.unavailable
            }
            return try await custody.groupActivity(host: host, group: group, after: after).presentation
          }
          guard let id = args["id"] as? String, let request = args["request"] as? String else { throw RemoteHostReadError.unavailable }
          try await custody.sendWorkRequest(request, id: id, host: host)
          return nil
        }
        reply(answer)
      } catch { failed(error) }
    }
  }

  /// One routine owner confirmation covers this phone's unlock and agent channels.
  private func custodySigner(_ applicant: RemotePhoneEnrollment) -> RemoteRoutineChannelSigner {
    if let custodySigner, custodySigner.applicant == ObjectIdentifier(applicant) { return custodySigner.signer }
    let signer = applicant.custodySigner(active: {
      UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
    }, confirm: { [weak self] in
      guard let self else { return false }
      let generation = homeGeneration
      return await confirmHosts(OwnerCheck.running?.reason ?? "Connect to your Atem hosts.", current: { [weak self] in
        self?.homeGeneration == generation
      })
    })
    custodySigner = (ObjectIdentifier(applicant), signer)
    return signer
  }

  private func confirmHosts(_ reason: String, current: () -> Bool) async -> Bool {
    let answer = await askOwner(reason, current: current)
    hostsOwnerUnavailable = answer == .unavailable
    return answer == .allowed
  }

  /// The one prompt for every host being opened.
  private func confirmAgents(_ generation: UUID) async -> Bool {
    let current = { [weak self] in self?.agentGeneration == generation }
    // Another question, such as accepting manager access, is answered first.
    while managerPrompt != nil, current(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    return await confirmHosts("Connect to your agents.", current: current)
  }

  /// A manager phone's home link challenges each host on connecting, and the
  /// host ends every agent channel when it answers. An agent link opened first
  /// would close at once, so wait for that host, up to a few seconds.
  private func homeSettled(_ host: String, current: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while current(), !Task.isCancelled, !homeHosts.contains(host), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private func confirmManagerAction(_ reason: String, current: () -> Bool) async -> Bool {
    await askOwner(reason, current: current) == .allowed
  }

  /// One question for each command, whatever the owner confirmed before.
  private func signCommand(_ request: SignRequest, _ asked: AtemSessionCommands.Question, _ names: PhoneCommands.Names) async throws -> Data {
    guard let applicant = agentApplicant else { throw RemoteChannelError.notReady }
    let epoch = contextID, host = HostDisplayName.isolated(names.host)
    let reason = asked.run == nil ? "Let Astation run commands on \(host)."
      : "Run “\(HostDisplayName.isolated(asked.start))” on \(host) in \(HostDisplayName.isolated(names.session))."
    guard await confirmManagerAction(reason, current: { [weak self] in
      self?.contextID == epoch && UIApplication.shared.isProtectedDataAvailable
    }) else { throw CancellationError() }
    return try applicant.signCommand(request)
  }

  /// iOS's own sheet, for text or a file.
  private func share(_ item: Any, reply: @escaping FlutterResult) {
    guard let presenter = foregroundPresenter() else {
      reply(FlutterError(code: "share_unavailable", message: nil, details: nil)); return
    }
    let share = UIActivityViewController(activityItems: [item], applicationActivities: nil)
    // An iPad shows it as a popover, which needs a place.
    share.popoverPresentationController?.sourceView = presenter.view
    share.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
      width: 0, height: 0)
    share.popoverPresentationController?.permittedArrowDirections = []
    presenter.present(share, animated: true) { reply(nil) }
  }

  /// What the user called themselves last, as a guest.
  private static let sessionName = "mobile.sessionName"

  /// A session without an agent. What becomes of it shows on its own channel.
  private func sessionCall(_ method: String, _ args: [String: Any], reply: @escaping FlutterResult) {
    func refuse(_ error: Error) { reply(FlutterError(code: "session_refused", message: RemoteRoomError.inSession(error), details: nil)) }
    func ask(_ work: @escaping (MobileAccountLogin) async throws -> Any?) {
      Task { [weak self] in
        do {
          guard let login = self?.accountLogin else { throw AccountLoginError.signInRequired }
          reply(try await work(login))
        } catch { refuse(error) }
      }
    }
    switch method {
    case "findSession":
      ask { login in
        guard let open = try await login.sessions().open() else { return nil }
        return ["session": open.id, "voiceAI": open.voiceAI, "people": open.people]
      }
    case "endFoundSession":
      let session = args["session"] as? String ?? ""
      ask { login in
        try await login.sessions().end(session)
        return nil
      }
    case "startSession":
      guard let id = args["id"] as? Int, let door = RemoteSession.Door(args["door"] as? [String: Any] ?? [:]) else {
        reply(FlutterMethodNotImplemented); return
      }
      do {
        guard let login = accountLogin else { throw AccountLoginError.signInRequired }
        let portal: RemoteRoomHTTP
        if case .link(_, let name) = door {
          UserDefaults.standard.set(name, forKey: Self.sessionName)
          portal = try login.guestSessions()
        } else { portal = try login.sessions() }
        meeting.start(id, door, muted: args["muted"] as? Bool == true, portal: portal, voice: PhoneTalkVoice())
        reply(nil)
      } catch { refuse(error) }
    default:
      meeting.handle(method, args)
      reply(nil)
    }
  }

  /// The CMD tab and its switch. What becomes of a call shows on the commands' own channel.
  private func commandCall(_ method: String, _ args: [String: Any], reply: @escaping FlutterResult) {
    guard let host = args["host"] as? String else { reply(FlutterMethodNotImplemented); return }
    let session = args["session"] as? String ?? "", run = args["run"] as? String ?? ""
    switch method {
    case "showCommands": commands.show(host, session, name: args["name"] as? String ?? "")
    case "hideCommands": commands.hide(host, session)
    case "typeCommand": commands.type(host, session, args["text"] as? String ?? "", number: args["number"] as? Int ?? 0)
    case "askCommand": commands.ask(host, args["session"] as? String)
    case "askInChat":
      let name = args["name"] as? String ?? "", again = args["again"] as? String
      guard let chat = connection(host)?.commandChat(args["target"] as? [String: Any] ?? [:], host: name) else {
        let why = "Not connected to \(name)."
        if let again { fileSender.notRun(again, why) }
        reply(why)
        return
      }
      // Another device's control may have stopped it, and then it takes over. The question comes with the next call.
      if let again { fileSender.retry(again, takeover: true, through: nil) }
      reply(commands.askInChat(args["text"] as? String ?? "", hasFiles: args["files"] as? Bool == true, in: chat, again: again))
      return
    case "confirmCommand":
      let names = PhoneCommands.Names(host: args["name"] as? String ?? "", session: args["chat"] as? String ?? "")
      Task { await commands.confirm(host, question: args["question"] as? String ?? "", names: names) }
    case "cancelCommand": commands.host(host).cancelQuestion()
    case "turnCommandsOff": commands.host(host).turnOff()
    case "stopCommand": commands.host(host).stop(run, session)
    case "commandAppeared": commands.host(host).appeared(run, session)
    case "commandMessage":
      reply(commands.run(host, session, run).map { run in
        let (text, file) = AtemSessionCommands.message(run, before: args["before"] as? String ?? "")
        return ["text": text, "file": file ?? NSNull(), "name": AtemSessionCommands.outputFile] as [String: Any]
      })
      return
    default:
      reply(commands.run(host, session, run).map(AtemSessionCommands.text))
      return
    }
    reply(nil)
  }

  /// A change to Atem credentials is signed after the owner's check, which shows what changes.
  private func confirmCredentialChanges(_ login: MobileAccountLogin) {
    login.confirmCredentialChange = { [weak self, weak login] summary in
      guard let self, let login else { return false }
      let epoch = self.contextID
      return await self.confirmManagerAction(summary, current: { [weak self, weak login] in
        guard let self, let login else { return false }
        return self.contextID == epoch && self.accountLogin === login && UIApplication.shared.isProtectedDataAvailable
      })
    }
    login.pairedWithoutCredentials = { [weak self, weak login] host in
      guard let self, let login, accountLogin === login else { return }
      notice = "Verification sent to " + host + ". Finish confirmation in Atem. " + RemotePhoneCredentialFollow.unchanged
      publish()
    }
  }

  private func removeQuestion(_ host: String) -> String {
    "Remove " + (HostNameCache().name(for: host).map(HostDisplayName.isolated) ?? host) + "?"
  }

  private enum OwnerAnswer { case allowed, denied, unavailable }

  /// The owner's Face ID, Touch ID or passcode. `unavailable` when they couldn't be asked: another prompt is open,
  /// the app isn't in front, or the system ended the prompt.
  private func askOwner(_ reason: String, current: () -> Bool) async -> OwnerAnswer {
    if OwnerCheck.running?.covers == true { return current() ? .allowed : .unavailable }
    // The app asks for its hosts while it opens, just before it is active.
    await becomeActive()
    guard managerPrompt == nil, current(), UIApplication.shared.applicationState == .active else { return .unavailable }
    let context = LAContext()
    managerPrompt = context
    defer { if managerPrompt === context { managerPrompt = nil } }
    return await withTaskCancellationHandler {
      let declined: [LAError.Code] = [.userCancel, .userFallback, .authenticationFailed]
      do {
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { return .denied }
      } catch let error as LAError where declined.contains(error.code) {
        return .denied
      } catch {
        return .unavailable
      }
      // For a moment after Face ID the app isn't active yet, and a page's next call would be refused.
      await becomeActive()
      guard current(), !Task.isCancelled else { return .unavailable }
      OwnerCheck.running?.allowed()
      return .allowed
    } onCancel: { context.invalidate() }
  }

  private func becomeActive() async {
    let deadline = ContinuousClock.now + .seconds(2)
    while UIApplication.shared.applicationState == .inactive, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
  }

  private func foregroundPresenter() -> UIViewController? {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive }),
      var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return nil }
    while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
    return top
  }

  /// What listens or shows the screen can always be stopped, also while the account changes.
  private static let hushing: Set = ["endTalk", "muteTalk", "stopTalkScreen", "endSession", "leaveSession", "muteSession", "stopSessionScreen",
    "keepAwake"]

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    if call.method == "takeOpenTarget" { reply(openTarget); openTarget = nil; return }
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "watchHostPresence" {
      if args["context"] as? String == contextID, let shown = args["visible"] as? Bool {
        hostListShown = shown
        updatePresencePolling()
      }
      reply(nil)
      return
    }
    let isHushing = Self.hushing.contains(call.method)
    if changingServer && call.method != "readState" && !isHushing {
      reply(FlutterError(code: "busy", message: "Station selection is in progress.", details: nil)); return
    }
    if accountLogin?.authorizing == true && !isHushing {
      if call.method == "setForeground" || call.method == "refresh" { reply(nil); return }
      if !["readState", "signOut", "selectEnvironment", "selectStation"].contains(call.method) {
        reply(FlutterError(code: "busy", message: "Finish the current sign-in first.", details: nil)); return
      }
    }
    switch call.method {
    // Before the saved sign-in is read it would show the sign-in page.
    case "readState": Task { await restoring?.value; reply(snapshot()) }
    case "refresh", "setForeground":
      guard call.method != "setForeground" || args["foreground"] as? Bool == true,
            accountLogin?.subject != nil else { reply(nil); return }
      accountOperation(reply: reply) { login in
        try await login.refresh()
        guard self.enrollmentAvailable, let owner = login.subject else { return nil }
        let epoch = self.contextID
        let existing = self.activeApplicant(owner)
        let state = try existing?.setupState() ?? RemotePhoneEnrollment.setupState(
          issuer: login.configuration.issuer, owner: owner, station: login.configuration.resource)
        if state != .notEnrolled {
          let applicant = try existing ?? login.phoneEnrollment()
          do {
            let current = {
              self.contextID == epoch && self.accountLogin === login && login.subject == owner
            }
            if state == .pending {
              try await applicant.refreshPublishedReplacement(current: current)
              return nil
            }
            _ = try await applicant.enrolledHosts(current: current)
            // A failed check keeps the last answer until the next refresh.
            if let offered = try? await applicant.hasManagerOffer(current: current), current() {
              self.managerOfferSeen = offered ? (owner, epoch) : nil
            }
            if call.method == "refresh", self.contextID == epoch, self.accountLogin === login, login.subject == owner {
              let log = try applicant.localMembership()
              for agents in self.agents where agents.matches(log) { agents.refreshHostDetails() }
            }
          } catch RemoteRecoveryError.busy {
            // An active manager operation is already refreshing this same protected list.
          } catch RemoteDeviceEnrollmentError.removed {
            self.stopRemovedDevice()
          }
        }
        return nil
      }
    case "readIntegrationRevocation":
      guard let login = accountLogin, let owner = login.subject, args["account"] as? String == owner,
            let epoch = args["context"] as? String, let genesis = args["genesis"] as? String,
            let head = args["head"] as? String, let id = args["integration"] as? String,
            let key = args["fingerprint"] as? String else {
        reply(FlutterError(code: "context_changed", message: "Reopen integrations on the current account.", details: nil)); return
      }
      func current() throws -> Bool {
        guard enrollmentAvailable, enrollment == nil, contextID == epoch, accountLogin === login, login.subject == owner,
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else { return false }
        let device = try activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
        let log = try device.localMembership()
        return try log.genesisHash() == genesis && log.head().hash == head && device.trustedDevices() != nil
      }
      Task {
        do {
          guard try current(), let portal = try login.integrationPortal(for: owner) else { throw AccountLoginError.changed }
          let rows = try await portal.owned(stationOrigin: login.configuration.resource)
          guard try current(), let row = rows.first(where: { $0.id == id && $0.r9Svc == key }),
                ["revoking", "revoked"].contains(row.state) else { throw AccountLoginError.changed }
          reply(["state": row.state, "pendingHostRevocation": row.pendingHostRevocation == true,
                 "stationRemoved": row.stationRemoved == true])
        } catch AccountLoginError.unavailable {
          reply(FlutterError(code: "portal_unavailable", message: "Portal is temporarily unavailable.", details: nil))
        } catch let error as URLError where [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                              .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code) {
          reply(FlutterError(code: "portal_unavailable", message: "Portal is temporarily unavailable.", details: nil))
        } catch {
          reply(FlutterError(code: "revocation_unavailable", message: "Refresh integrations to check Station cleanup.", details: nil))
        }
      }
    case "reviewIntegrations", "reviewIntegrationAccess", "approveIntegrationAccess", "removeRevokedIntegration":
      let removing = call.method == "removeRevokedIntegration"
      let signing = removing || call.method == "approveIntegrationAccess"
      let reviewingAccess = call.method == "reviewIntegrationAccess"
      let actionID = args["id"] as? Int
      guard enrollmentAvailable, enrollment == nil, !signing || (actionID != nil && integrationAction == nil),
            let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, let epoch = args["context"] as? String, epoch == contextID,
            let genesis = args["genesis"] as? String, UIApplication.shared.applicationState != .background else {
        reply(FlutterError(code: "context_changed", message: "Reopen integrations on the current account.", details: nil)); return
      }
      let generation = homeGeneration
      let task = accountOperation(reply: reply) { selected in
        defer { if signing, self.integrationAction?.id == actionID { self.integrationAction = nil } }
        let current = {
          !Task.isCancelled && (!(signing || reviewingAccess) || self.homeGeneration == generation) &&
            self.accountLogin === login && selected === login && login.subject == owner &&
            self.contextID == epoch && self.enrollment == nil && UIApplication.shared.isProtectedDataAvailable &&
            UIApplication.shared.applicationState != .background
        }
        guard current() else { throw AccountLoginError.changed }
        let device = try self.activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
        guard try device.localMembership().genesisHash() == genesis, try device.trustedDevices() != nil else {
          throw AccountLoginError.changed
        }
        #if DEBUG || ASTATION_DEV_PHONE_MANAGER
        let enrollmentStation = ProcessInfo.processInfo.environment["ASTATION_ENROLLMENT_TEST_STATION"]
        #else
        let enrollmentStation: String? = nil
        #endif
        if removing {
          guard let id = args["integration"] as? String, let head = args["head"] as? String,
                let member = args["service"] as? String, let key = args["fingerprint"] as? String else { throw AccountLoginError.changed }
          try await device.removeRevokedIntegration(id, genesis: genesis, head: head, device: member, fingerprint: key,
            current: current) { await self.confirmManagerAction($0, current: current) }
          return nil
        }
        if signing {
          guard let id = args["integration"] as? String, let operation = args["approvalId"] as? String,
                let resume = args["resume"] as? Bool else { throw AccountLoginError.changed }
          try await device.approveIntegration(id, operation: operation, genesis: genesis,
            reviewed: resume ? nil : self.integrationReview, enrollmentStation: enrollmentStation, current: current,
            confirmConnections: { await self.confirmManagerAction("Connect to your paired Atem hosts to check this integration.", current: current) },
            confirm: { await self.confirmManagerAction($0, current: current) })
          self.integrationReview = nil
          return nil
        }
        if reviewingAccess {
          guard let id = args["integration"] as? String, let head = args["head"] as? String,
                let hosts = args["hosts"] as? [String], let marks = args["markTasks"] as? Bool,
                let sessions = args["sessions"] as? [String], let groups = args["groups"] as? [String],
                let change = RemoteIntegrationChange(rawValue: args["change"] as? String ?? "approve")
          else { throw AccountLoginError.changed }
          let (record, approval) = try await device.reviewIntegration(id, genesis: genesis, head: head, hosts: hosts,
            sessions: sessions.isEmpty ? nil : sessions, groups: groups.isEmpty ? nil : groups, markTasks: marks,
            change: change, sdkPublicKey: args["sdkPublicKey"] as? String, enrollmentStation: enrollmentStation,
            on: login.integrationStation(for: owner), current: current)
          let review = try RemoteServiceReview(approval: approval)
          guard current() else { throw AccountLoginError.changed }
          self.integrationReview = (record, approval)
          var fields: [String: Any] = ["approvalId": approval.operationID, "change": approval.change.rawValue,
                  "integration": record.id, "name": record.name, "head": review.predecessor, "service": review.serviceID,
                  "hosts": review.hosts, "sessions": review.sessions ?? [], "groups": review.groups ?? [],
                  "operations": review.operations, "expiresAtMs": Int64((review.expiresAt.timeIntervalSince1970 * 1000).rounded()),
                  "fingerprint": approval.fingerprint]
          if let previous = approval.previousExpiry { fields["previousExpiryMs"] = Int64(previous) }
          return fields
        }
        let overview = try await device.integrationOverview(current: current)
        let records = overview.selected
        let log = try device.localMembership()
        guard current(), log.genesisHash() == genesis else { throw AccountLoginError.changed }
        let pending = try device.pendingIntegration(in: records)
        let now = RemoteSystemClock.now()
        let grants = try PortalIntegrationRecord.approvedGrants(for: records, in: log, now: now)
        let removals = try RemoteServiceRemoval.reviews(records, in: log)
        let completed = try RemoteServiceRemoval.completed(records, in: log)
        return ["pendingElsewhere": overview.pendingElsewhere.map { ["name": $0.name, "station": $0.stationOrigin] },
          "records": try records.map { record in
          var row: [String: Any] = ["id": record.id, "name": record.name, "state": record.state, "scopes": record.scopes,
            "expiresAt": record.expiresAt, "canReview": record.canReviewAccess, "changeHead": log.head().hash,
            "stationRemoved": record.stationRemoved == true, "pendingHostRevocation": record.pendingHostRevocation == true,
            "canEnrollSDK": enrollmentStation == record.stationOrigin && record.acceptsSDKViewKey,
            "canRenew": try record.extendsSignedService(in: log, at: now.wallMs)]
          if let pending, pending.id == record.id {
            row["pendingApproval"] = pending.operation
            row["pendingChange"] = pending.change.rawValue
          }
          if let grant = grants[record.id] {
            row["canRestrictSessions"] = try record.canRestrictSessions(in: log, at: now.wallMs)
            row["approvedAccess"] = ["hosts": grant.scope.hosts, "operations": grant.scope.ops,
              "sessions": grant.scope.sessions ?? [], "groups": grant.scope.groups ?? [],
              "expiresAtMs": Int64(grant.expiresAt), "head": log.head().hash] as [String: Any]
          }
          if let removal = removals[record.id] {
            row["removal"] = ["service": removal.device, "fingerprint": removal.fingerprint, "head": log.head().hash]
          }
          if completed.contains(record.id) {
            row["removalComplete"] = true
            row["r9Svc"] = record.r9Svc
          }
          return row
        }]
      }
      if signing, let actionID, let task { integrationAction = (actionID, task) }
    case "signIn", "switchAccount":
      let choosing = call.method == "switchAccount"
      if choosing {
        suspendHome()
        enrollment?.accountChanged()
        homeApplicant = nil
        homeOwner = nil
      }
      accountOperation(reply: reply, reset: true, accountSelection: choosing) { [discussion, meeting] login in
        if choosing {
          await discussion.finish(within: .seconds(3))
          await meeting.accountLeaves()
        }
        try await login.signIn(selectAccount: choosing)
        return nil
      }
    case "signOut":
      suspendHome()
      enrollment?.accountChanged()
      accountOperation(reply: reply, reset: true) { [discussion, meeting] login in
        await discussion.finish(within: .seconds(3))
        await meeting.accountLeaves()
        try await login.signOut()
        ChatPictures.removeOriginals()
        return nil
      }
    case "verifyLogin":
      guard developmentBuild else { reply(FlutterMethodNotImplemented); return }
      accountOperation(reply: reply) { try await $0.verifyLogin() }
    case "selectEnvironment":
      guard developmentBuild, let selected = args["environment"] as? String,
            ["development", "production"].contains(selected) else {
        reply(FlutterError(code: "invalid_environment", message: "Server selection is available in development builds.", details: nil))
        return
      }
      selectServer(environment: selected, station: savedStation(for: selected), reply: reply)
    case "renameDevice":
      guard args["context"] as? String == contextID, let name = args["name"] as? String else {
        reply(FlutterError(code: "context_changed", message: "Open This Phone again.", details: nil)); return
      }
      if let failure = renameDevice(name) { reply(failure); return }
      revision += 1
      reply(nil)
      sink?(snapshot())
    case "foldGroups":
      UserDefaults.standard.set(args["folded"] as? Bool == true, forKey: "mobile.groupsFolded")
      revision += 1
      reply(nil)
      sink?(snapshot())
    case "selectStation":
      guard args["context"] as? String == contextID, let station = args["station"] as? String else {
        reply(FlutterError(code: "context_changed", message: "Open Station settings again.", details: nil)); return
      }
      selectServer(environment: environment, station: station, reply: reply)
    case "openExternal", "openSignIn":
      guard let text = args["url"] as? String, let url = URL(string: text),
            url.scheme == "https" || (url.scheme == "http" && call.method == "openExternal"),
            let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil else {
        reply(FlutterError(code: "invalid_url", message: "This link cannot be opened safely.", details: nil))
        return
      }
      if call.method == "openSignIn" {
        // Leaving the app closes the agent connection (`suspendHome`), and the
        // host ends a sign-in whose connection is gone. A sheet keeps the app
        // active and the page underneath in place.
        guard let presenter = foregroundPresenter() else {
          reply(FlutterError(code: "browser_unavailable", message: "Open Astation again to sign in.", details: nil)); return
        }
        let page = SFSafariViewController(url: url)
        page.modalPresentationStyle = .pageSheet
        presenter.present(page, animated: true) { reply(nil) }
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in
        reply(opened ? nil : FlutterError(code: "browser_unavailable", message: "The browser could not open this link.", details: nil))
      }
    case "enrollDevice": presentEnrollment(reply, destination: .setup)
    case "forgetRemovedDevice":
      guard enrollmentAvailable, enrollment == nil, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, args["context"] as? String == contextID,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open Account again and retry.", details: nil)); return
      }
      // The applicant already open holds the identity store's lock; reuse it rather than open a second one.
      let device = activeApplicant(owner)
      suspendHome()
      homeApplicant = nil
      homeOwner = nil
      accountOperation(reply: reply, reset: true) { selected in
        guard selected === login, login.subject == owner else { throw AccountLoginError.changed }
        try (device ?? login.phoneEnrollment()).forgetRemovedDevice()
        return nil
      }
    case "finishSetup":
      guard let login = accountLogin, let owner = login.subject, args["account"] as? String == owner,
            let epoch = args["context"] as? String, epoch == contextID, enrollment == nil,
            UIApplication.shared.applicationState == .active else {
        reply(FlutterError(code: "context_changed", message: "Open Account again to finish setup.", details: nil)); return
      }
      let generation = homeGeneration
      accountOperation(reply: reply) { selected in
        let current = {
          self.contextID == epoch && self.accountLogin === login && selected === login && login.subject == owner
            && self.homeGeneration == generation && self.enrollment == nil && UIApplication.shared.isProtectedDataAvailable
            && UIApplication.shared.applicationState != .background
        }
        guard self.enrollmentAvailable, current() else { throw AccountLoginError.changed }
        let device = try self.activeApplicant(owner) ?? login.phoneEnrollment()
        try await device.finishSetup(current: current) {
          await self.confirmManagerAction("Record this account as your hosts' owner.", current: current)
        }
        return nil
      }
    case "cancelIntegrationChange":
      if args["context"] as? String == contextID, let id = args["id"] as? Int, integrationAction?.id == id {
        integrationAction?.task.cancel()
      }
      reply(nil)
    case "endVerifierCheck":
      if let run = verifierCheck, args["id"] as? String == run.id {
        verifierCheck = nil
        verifierGeneration = UUID()
      }
      reply(nil)
    case "beginVerifierCheck", "pollVerifierCheck":
      guard enrollmentAvailable, let login = accountLogin, let owner = login.subject, owner == args["account"] as? String,
            let epoch = args["context"] as? String, contextID == epoch else {
        reply(FlutterError(code: "context_changed", message: "Reopen the check from Account.", details: nil)); return
      }
      let starting = call.method == "beginVerifierCheck"
      if starting { verifierGeneration = UUID(); verifierCheck = nil }
      else if verifierCheck == nil || verifierCheck?.id != args["id"] as? String {
        reply(FlutterError(code: "context_changed", message: "Reopen the check from Account.", details: nil)); return
      }
      let generation = verifierGeneration
      Task { @MainActor in
        let sameContext = {
          self.verifierGeneration == generation && self.accountLogin === login && login.subject == owner && self.contextID == epoch
        }
        let current = {
          sameContext() && UIApplication.shared.isProtectedDataAvailable && UIApplication.shared.applicationState == .active
        }
        do {
          guard current() else { throw AccountLoginError.changed }
          let existing = activeApplicant(owner)
          if existing == nil {
            guard try RemotePhoneEnrollment.setupState(issuer: login.configuration.issuer, owner: owner,
              station: login.configuration.resource) == .enrolled else { throw AccountLoginError.changed }
          }
          let device = try existing ?? login.phoneEnrollment(existingOnly: true)
          if starting {
            let run = try await device.beginVerifierCheck(current: current)
            guard current() else { throw AccountLoginError.changed }
            verifierCheck = run
            reply(["id": run.id, "member": run.member, "slot": RemotePhoneVerifierCheck.slot, "process": run.process, "version": Int(run.version)])
          } else {
            guard let run = verifierCheck, run.id == args["id"] as? String else { throw AccountLoginError.changed }
            let answered = try await device.answerVerifierCheck(run, current: current)
            guard current() else { throw AccountLoginError.changed }
            reply(answered)
          }
        } catch {
          // Leaving the foreground can beat Flutter's lifecycle event here; the screen pauses and reopens, so it isn't a change.
          let away = sameContext() && !current()
          let retired = !away && (!current() || error as? AccountLoginError == .changed || error as? RemoteVerifierGateError == .staleMembership ||
            [.wrongContext, .removed, .notManager].contains(error as? RemoteDeviceEnrollmentError))
          if retired && verifierGeneration == generation { verifierGeneration = UUID(); verifierCheck = nil }
          reply(FlutterError(code: retired ? "context_changed" : "verifier_unavailable",
            message: retired ? "The device or list changed. Reopen the check from Account."
              : away ? "Paused while Astation is in the background." : Self.verifierFailureText(error), details: nil))
        }
      }
    case "hostLock", "lockHost", "unlockHost", "denyHostUnlock", "endHostSessions", "setAutomaticUnlock":
      hostLock(call.method, args, reply: reply)
    case "agentRequests", "answerAgentRequest", "replyToAgentRequest", "sessionAccesses", "removeSessionAccess":
      agentRequests(call.method, args, reply: reply)
    case "dismissCustodyNotice":
      guard args["context"] as? String == contextID, let custody, custodyApplicant() != nil,
            let id = args["id"] as? String, id.utf8.count <= 64 else {
        reply(FlutterError(code: "context_changed", message: "This request has ended.", details: nil)); return
      }
      custody.dismissNotice(id)
      reply(nil)
    case "retryHostRemoval", "cancelHostRemoval", "dismissHostRemoval":
      guard args["context"] as? String == contextID, let custody, custodyApplicant() != nil,
            let host = args["host"] as? String, host.utf8.count <= 128 else {
        reply(FlutterError(code: "context_changed", message: "This removal has ended.", details: nil)); return
      }
      switch call.method {
      case "retryHostRemoval": custody.retryRemoval(host)
      case "cancelHostRemoval": custody.cancelRemoval(host)
      default: custody.dismissRemoval(host)
      }
      reply(nil)
    // The owner confirmed in the app; no biometric prompt.
    case "deleteUnreadableRows":
      guard args["context"] as? String == contextID, let custody, custodyApplicant() != nil,
            let kid = args["kid"] as? String, kid.utf8.count <= 64, let count = args["count"] as? Int, count > 0 else {
        reply(FlutterError(code: "context_changed", message: "Open Account again and retry.", details: nil)); return
      }
      Task { @MainActor in
        do {
          try await custody.keys.deleteUnreadable(kid: kid, count: count)
          reply(nil)
        } catch {
          let failure = RemotePhoneCredentialPage.failure(error)
          reply(FlutterError(code: failure.code, message: failure.message, details: nil))
        }
      }
    // The owner's own key change: the rotation a removal starts, once they confirm.
    case "changeAccountKey":
      guard enrollmentAvailable, enrollment == nil, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, let epoch = args["context"] as? String, epoch == contextID,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open Devices and Security again and retry.", details: nil)); return
      }
      let generation = homeGeneration
      accountOperation(reply: reply) { selected in
        let current = {
          self.homeGeneration == generation && self.contextID == epoch && self.accountLogin === login && selected === login
            && login.subject == owner && self.enrollment == nil && UIApplication.shared.isProtectedDataAvailable
            && UIApplication.shared.applicationState != .background
        }
        guard current() else { throw AccountLoginError.changed }
        let device = try self.activeApplicant(owner) ?? login.phoneEnrollment()
        try await device.changeKey(current: current) {
          await self.confirmManagerAction("Change the account key", current: current)
        }
        return nil
      }
    case "offerManagerAccess", "checkManagerOffer", "withdrawManagerOffer":
      guard enrollmentAvailable, enrollment == nil, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, let epoch = args["context"] as? String, epoch == contextID,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open Account again to review manager access.", details: nil)); return
      }
      let generation = homeGeneration
      Task { @MainActor in
        let current = {
          self.homeGeneration == generation && self.contextID == epoch && self.accountLogin === login
            && login.subject == owner && self.enrollment == nil && UIApplication.shared.isProtectedDataAvailable
            && UIApplication.shared.applicationState != .background
        }
        do {
          guard current() else { throw AccountLoginError.changed }
          let device = try self.activeApplicant(owner) ?? login.phoneEnrollment()
          let status: RemotePhoneManagerOfferStatus
          if call.method == "offerManagerAccess" {
            guard let genesis = args["genesis"] as? String, let head = args["head"] as? String,
                  let id = args["device"] as? String, try device.trustedDevices()?.contains(where: {
              $0.device == id && $0.genesis == genesis && $0.head == head && !$0.roles.contains("manage")
            }) == true else { throw RemoteRecoveryError.requiresReview }
            status = try await device.offerManagerAccess(to: id, name: PhoneDeviceName.current, current: current) {
              await self.confirmManagerAction("Offer manager access to \(id).", current: current)
            }
          } else {
            status = try await device.managerOfferStatus(withdraw: call.method == "withdrawManagerOffer", current: current)
          }
          guard current() else { throw AccountLoginError.changed }
          self.publish()
          reply(Self.offerPresentation(status))
        } catch let error as RemoteManagerReviewError {
          // The device is a manager now; only its account keys are still owed.
          self.publish()
          switch error {
          case .keysNotSent(let device), .keysNotHeld(let device):
            reply(["state": "added", "device": device, "notice": error.localizedDescription])
          default:
            reply(FlutterError(code: "manager_offer_failed", message: error.localizedDescription, details: nil))
          }
        } catch {
          self.publish()
          let changed = !current() || error as? AccountLoginError == .changed
          let message = changed ? "Open Account again to review manager access."
            : error as? RemoteRecoveryError == .busy ? "Another change is in progress. Try again in a moment."
            : error.localizedDescription
          reply(FlutterError(code: changed ? "context_changed" : "manager_offer_failed", message: message, details: nil))
        }
      }
    case "decideRecovery", "changeDeviceRole", "removeTrustedDevice", "removeHost":
      let removing = call.method == "removeTrustedDevice" || call.method == "removeHost"
      guard enrollmentAvailable, enrollment == nil, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, let epoch = args["context"] as? String, epoch == contextID,
            let genesis = args["genesis"] as? String, let head = args["head"] as? String,
            let allow = removing ? true : args["allow"] as? Bool,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Refresh the device list and review the change again.", details: nil)); return
      }
      let generation = homeGeneration
      accountOperation(reply: reply) { selected in
        let current = {
          self.homeGeneration == generation && self.contextID == epoch && self.accountLogin === login && selected === login
            && login.subject == owner && self.enrollment == nil && UIApplication.shared.isProtectedDataAvailable
            && UIApplication.shared.applicationState != .background
        }
        guard current() else { throw AccountLoginError.changed }
        let device = try self.activeApplicant(owner) ?? login.phoneEnrollment()
        let credentials = RemotePhoneCredentialFollow(current: current)
        if call.method == "removeHost" {
          guard let id = args["host"] as? String, let trust = PhoneAgentWorkspace.counter(args["trustGeneration"]) else {
            throw RemoteRecoveryError.requiresReview
          }
          try await device.removeHost(genesis: genesis, head: head, host: id, generation: trust, current: current, credentials: credentials) {
            await self.confirmManagerAction(self.removeQuestion(id), current: current)
          }
        } else if removing {
          guard let id = args["device"] as? String, try device.trustedDevices()?.contains(where: {
            $0.device == id && $0.genesis == genesis && $0.head == head
          }) == true else { throw RemoteRecoveryError.requiresReview }
          try await device.removeTrustedDevice(genesis: genesis, head: head, device: id, current: current, credentials: credentials) {
            await self.confirmManagerAction("Remove all Atem access for " + id + " on this device list?", current: current)
          }
        } else if call.method == "changeDeviceRole" {
          guard let id = args["device"] as? String, let row = try device.trustedDevices()?.first(where: {
            $0.device == id && $0.genesis == genesis && $0.head == head
          }) else { throw RemoteRecoveryError.requiresReview }
          try await device.changeDeviceRole(on: row, control: allow, current: current, credentials: credentials) {
            let reason = row.roles.contains("manage") ? "Remove manager access from \(id) and let it "
              + (allow ? "control agents and answer their approval requests?" : "only view agents?")
              : allow ? "Allow \(id) to control agents and answer their approval requests?"
              : "Remove \(id)'s permission to control agents and answer their approval requests?"
            return await self.confirmManagerAction(reason, current: current)
          }
        } else {
          guard let target = args["target"] as? String else { throw RemoteRecoveryError.requiresReview }
          try await device.decideRecovery(genesis: genesis, head: head, target: target, allow: allow, current: current,
            credentials: credentials) { row in
            let reason = allow ? "Approve recovery for \(row.device) with \(row.roles.joined(separator: ", ")) access?"
              : "Decline recovery for \(row.device)?"
            return await self.confirmManagerAction(reason, current: current)
          }
        }
        try credentials.check("The device list was changed.")
        return nil
      }
    case "pairHost":
      guard args["context"] as? String == contextID else {
        reply(FlutterError(code: "context_changed", message: "Refresh the account before pairing.", details: nil))
        return
      }
      presentEnrollment(reply, destination: .pairHost)
    case "requestManagerAccess":
      guard let owner = accountLogin?.subject, args["account"] as? String == owner,
            args["context"] as? String == contextID else {
        reply(FlutterError(code: "context_changed", message: "Reopen manager access for this account.", details: nil))
        return
      }
      // The screen shows the offer itself; the next refresh brings the notice back if it's still open.
      managerOfferSeen = nil
      presentEnrollment(reply, destination: .managerAccess)
    case "takeManagerKeys":
      guard let login = accountLogin, let owner = login.subject, args["account"] as? String == owner,
            args["context"] as? String == contextID else { reply(nil); return }
      takeManagerKeys(login: login, owner: owner, reply: reply)
    case "reviewManagerRequests":
      guard let owner = accountLogin?.subject, args["account"] as? String == owner,
            args["context"] as? String == contextID, let request = args["request"] as? String else {
        reply(FlutterError(code: "context_changed", message: "Reopen manager requests for this account.", details: nil))
        return
      }
      presentEnrollment(reply, destination: .managerRequests(request))
    case "inviteDevice":
      guard let owner = accountLogin?.subject, args["account"] as? String == owner,
            args["context"] as? String == contextID else {
        reply(FlutterError(code: "context_changed", message: "Open Devices and Security again to add a device.", details: nil))
        return
      }
      presentEnrollment(reply, destination: .inviteDevice)
    case "showRecoveryKit", "showEncryptionRecoveryKey":
      guard let owner = accountLogin?.subject, args["account"] as? String == owner,
            args["context"] as? String == contextID, let genesis = args["genesis"] as? String else {
        reply(FlutterError(code: "context_changed", message: "Refresh Account to review recovery options.", details: nil))
        return
      }
      if call.method == "showEncryptionRecoveryKey" {
        guard let kid = args["kid"] as? String, kid.utf8.count == 8 else {
          reply(FlutterError(code: "context_changed", message: "Refresh Account to review the account key.", details: nil)); return
        }
        presentEnrollment(reply, destination: .recoveryKit(genesis, kid))
      } else {
        presentEnrollment(reply, destination: .recoveryKit(genesis, nil))
      }
    case "connectHost":
      guard args["context"] as? String == contextID, enrollmentAvailable, enrollment == nil,
            inUse, UIApplication.shared.isProtectedDataAvailable,
            let login = accountLogin, let owner = login.subject, let id = args["host"] as? String,
            let trust = PhoneAgentWorkspace.counter(args["trustGeneration"]) else {
        reply(FlutterError(code: "context_changed", message: "Return to Agents and choose the host again.", details: nil))
        return
      }
      do {
        let applicant = try activeApplicant(owner) ?? login.phoneEnrollment()
        if agents.contains(where: { $0.owner != owner }) { disconnectAgents() }
        let host = try applicant.savedHosts().first { $0.atem_device_id == id && $0.host_trust_gen == trust }
        guard let host else { throw RemoteDeviceEnrollmentError.wrongContext }
        if let open = connection(id) {
          if open.host == host && !open.profileReconnectRequired && (open.online || open.connecting) { reply(nil); return }
          closeAgents(open)
        }
        let open = agents.filter { $0.online || $0.connecting }
        // One chat is open and one discussed at most, so another host is always free to close.
        if open.count >= Self.openHosts,
           let unused = open.first(where: { !$0.hasOpenChat && !discussion.isAbout(host: $0.host.atem_device_id) }) { closeAgents(unused) }
        let generation = agentGeneration
        let epoch = contextID
        let membership = try applicant.localMembership()
        // As `resumeHome`: only a manager phone runs a home link.
        let manager = try applicant.hasManagerSetup() && applicant.hasEnrollmentCheckpoint()
        let launchScope = hashFields(fields: ["astation-phone-launches-v1", login.configuration.issuer, owner,
          login.configuration.resource, membership.accountId(), membership.genesisHash(), applicant.deviceID,
          host.atem_device_id, String(host.host_trust_gen)].map { Data($0.utf8) })
        let tasks = agentTasks[host] ?? RemoteAgentTasks(host: host)
        agentTasks[host] = tasks
        let schedules = hostSchedules[host] ?? PhoneSchedules()
        hostSchedules[host] = schedules
        let workspace = PhoneAgentWorkspace(owner: owner, host: host, deviceID: applicant.deviceID, tasks: tasks, schedules: schedules,
          files: fileSender, commands: commands.host(host.atem_device_id), membership: applicant.localMembership,
          openJournal: { [weak self] log, device in
            guard let self else { throw RemoteDeviceEnrollmentError.wrongContext }
            return try sharedJournal(log, device)
          },
          openLaunchStore: { try RemoteRecoveryStore(accountID: launchScope, operation: "phone-launches") },
          openLink: { [weak self] quietly, current, observe in
            let confirm = { [weak self] in await self?.confirmAgents(generation) == true }
            try await applicant.confirmAgents(current: current, quietly: quietly, confirm: confirm)
            if manager { await self?.homeSettled(host.atem_device_id, current: current) }
            return try await applicant.connect(to: host, current: current, quietly: quietly, confirm: confirm, observe: observe)
          }, current: { [weak self, weak login] in
          guard let self, let login else { return false }
          return self.agentGeneration == generation && self.contextID == epoch && self.accountLogin === login && login.subject == owner
        }, changed: { [weak self] in self?.scheduleAgentUpdate(generation) })
        workspace.declined = { [weak self] in self?.agents.forEach { $0.decline() } }
        workspace.discusses = { [weak self] in self?.discussion.discusses($0) == true }
        workspace.credReported = { [weak self] cred in self?.custody?.credReported(cred, host: host.atem_device_id) }
        workspace.channelReady = { [weak self] in self?.custody?.channelReady(host.atem_device_id) }
        workspace.activityChanged = { [weak self] entry in self?.custody?.activity(entry, host: host.atem_device_id) }
        workspace.agentsChanged = { [weak self] in self?.custody?.agentsChanged(host.atem_device_id) }
        workspace.workspacesListed = { [weak login] in login?.seenRepos.read($0, from: host.atem_device_id) }
        agents.append(workspace)
        agentApplicant = applicant
        publish()
        workspace.connect()
        reply(nil)
      } catch {
        publish()
        reply(FlutterError(code: "host_changed", message: error.localizedDescription, details: nil))
      }
    case "listWorkspaces", "browseWorkspace", "launchAgent", "queryLaunch", "signInStart", "signInCode", "signInCancel":
      guard args["context"] as? String == contextID, let agents = connection(args["host"]), agents.owner == accountLogin?.subject,
            PhoneAgentWorkspace.counter(args["trustGeneration"]) == agents.host.host_trust_gen,
            let applicant = agentApplicant,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
            let log = try? applicant.localMembership(), agents.matches(log) else {
        reply(FlutterError(code: "launch_unavailable", message: "Reconnect to this host.", details: nil)); return
      }
      if call.method == "listWorkspaces" || call.method == "browseWorkspace" {
        let head = log.head().hash
        guard let welcome = agents.welcome, args["attachment"] as? String == welcome.attachmentGen,
              args["deviceListHead"] as? String == head else {
          reply(FlutterError(code: "workspace_changed", message: "Reconnect to the host.", details: nil)); return
        }
        var folder: (root: String, path: String)?
        if call.method == "browseWorkspace" {
          guard let root = args["root"] as? String, let path = args["path"] as? String else {
            reply(FlutterError(code: "invalid_folder", message: "Choose a host folder.", details: nil)); return
          }
          folder = (root, path)
        }
        agents.readWorkspaces(folder: folder) { [weak self, weak agents] answer in
          guard let self, let agents, agents.online, self.contextID == args["context"] as? String,
                agents.owner == self.accountLogin?.subject, agents.welcome?.attachmentGen == welcome.attachmentGen,
                let current = try? applicant.localMembership(), agents.matches(current), current.head().hash == head else {
            reply(FlutterError(code: "workspace_changed", message: "Reconnect to the host.", details: nil)); return
          }
          switch answer {
          case .success(let result):
            if folder == nil { agents.workspacesListed?(result) }
            if let bytes = try? JSONSerialization.data(withJSONObject: result) { reply(String(decoding: bytes, as: UTF8.self)) }
            else { reply(FlutterError(code: "workspace_unavailable", message: "Could not read the host reply.", details: nil)) }
          case .failure(.refused("busy")): reply(FlutterError(code: "workspace_busy", message: "Atem is reading its folders.", details: nil))
          case .failure: reply(FlutterError(code: "workspace_unavailable", message: "Could not read workspaces on this connection.", details: nil))
          }
        }
        return
      }
      if call.method == "launchAgent" {
        guard let welcome = agents.welcome,
              args["attachment"] as? String == welcome.attachmentGen,
              args["deviceListHead"] as? String == log.head().hash,
              let profile = args["profileId"] as? String,
              let revision = PhoneAgentWorkspace.counter(args["profileRevision"]),
              let workspace = args["workspace"] as? [String: String],
              args["auth"] == nil || args["auth"] is String, args["model"] == nil || args["model"] is String,
              args["group"] == nil || args["group"] is String,
              let receipt = try? agents.launch(profile: profile, revision: revision, workspace: workspace,
                auth: args["auth"] as? String, model: args["model"] as? String, group: args["group"] as? String) else {
          reply(FlutterError(code: "launch_unavailable", message: "Refresh the host and choose an agent and workspace again.", details: nil)); return
        }
        reply(receipt); return
      }
      if call.method.hasPrefix("signIn") {
        let action: RemoteLaunchSignInAction?
        switch call.method {
        case "signInStart": action = (args["kind"] as? String).map { .start(kind: $0) }
        case "signInCode": action = (args["code"] as? String).map { .code($0) }
        default: action = .cancel
        }
        guard let id = args["requestId"] as? String, let action else {
          reply(FlutterError(code: "sign_in_unavailable", message: "Check the sign-in step and try again.", details: nil)); return
        }
        Task {
          do { reply(try await agents.signIn(requestID: id, action)) }
          catch {
            reply(FlutterError(code: "sign_in_unavailable", message: (error as? PhoneAgentRequestError)?.errorDescription
              ?? "Reconnect to this host to continue the sign-in.", details: nil))
          }
        }
        return
      }
      guard let id = args["requestId"] as? String, let receipt = try? agents.checkLaunch(requestID: id) else {
        reply(FlutterError(code: "launch_unavailable", message: "Reconnect to this host to check the saved launch.", details: nil)); return
      }
      reply(receipt)
    case "leaveConversation":
      if args["context"] as? String == contextID, let target = args["target"] as? [String: Any] {
        connection(target["host"])?.leave(target)
      }
      reply(nil)
    case "watchConversation", "loadEarlier":
      guard args["context"] as? String == contextID, let target = args["target"] as? [String: Any],
            let agents = connection(target["host"]),
            // A host can connect while the Face ID sheet is still closing, when the app is only inactive.
            inUse, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Reconnect to the host to open this chat.", details: nil)); return
      }
      do {
        try agents.watch(target, earlier: call.method == "loadEarlier")
        // One chat is open at a time, on whichever host.
        for other in self.agents where other !== agents { other.leaveChat() }
        used(agents)
        if call.method == "watchConversation", let opened = agents.openedConversation, let login = accountLogin,
           let applicant = agentApplicant, let log = try? applicant.localMembership(), agents.matches(log) {
          do { try chatStore(login: login, owner: agents.owner, log: log, device: applicant.deviceID).remember(opened) }
          catch { recentChatStore = nil; notice = "Chat opened. This phone could not save it for next time." }
        }
        reply(nil)
      } catch { reply(FlutterError(code: "chat_unavailable", message: "This session's chat is unavailable. Refresh the agent list.", details: nil)) }
    case "markApprovalSeen":
      if args["context"] as? String == contextID, let agents = connection((args["target"] as? [String: Any])?["host"]),
         UIApplication.shared.isProtectedDataAvailable,
         UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).contains(where: {
           $0.activationState == .foregroundActive && $0.keyWindow?.rootViewController is FlutterViewController &&
             $0.keyWindow?.rootViewController?.presentedViewController == nil
         }) {
        try? agents.markApprovalSeen(args)
      }
      reply(nil)
    case "sendPrompt", "interruptTurn", "requestControl", "releaseControl", "stopAgent", "answerApproval", "revokeRule",
         "setModel", "sendTask", "removeTask", "sendAnyway":
      guard args["context"] as? String == contextID, let target = args["target"] as? [String: Any],
            let agents = connection(target["host"]),
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Reconnect to the host to continue.", details: nil)); return
      }
      Task {
        do {
          if call.method == "sendPrompt", let text = args["text"] as? String {
            let ids = args["files"] as? [String] ?? []
            let files = ids.compactMap { pickedFiles[$0] }
            guard files.count == ids.count else { throw RemoteChannelError.invalidInput }
            try agents.send(target, text: text, files: files)
            for id in ids { pickedFiles[id] = nil }
            showFiles()
            reply(nil)
          } else if call.method == "interruptTurn", let review = args["review"] as? String {
            reply(try await agents.interrupt(target, review: review))
          } else if call.method == "requestControl", let attachment = args["attachment"] as? String {
            reply(try await agents.requestControl(target, attachment: attachment))
          } else if call.method == "sendAnyway" {
            reply(try await agents.sendAnyway(target))
          } else if call.method == "releaseControl", let lease = args["lease"] as? String {
            try agents.releaseControl(target, lease: lease)
            reply(nil)
          } else if call.method == "stopAgent", let lease = args["lease"] as? String {
            reply(try await agents.stopAgent(target, lease: lease))
          } else if call.method == "answerApproval" || call.method == "revokeRule" {
            reply(try await agents.decide(args, revoke: call.method == "revokeRule"))
          } else if call.method == "setModel", let model = args["model"] as? String {
            reply(try await agents.setModel(target, model: model))
          } else if call.method == "sendTask", let text = args["text"] as? String,
                    let deadline = PhoneAgentWorkspace.counter(args["deadline"]) {
            reply(try await agents.sendTask(target, text: text, deadline: deadline))
          } else if call.method == "removeTask", let task = args["taskId"] as? String {
            try agents.removeTask(target, taskID: task)
            reply(nil)
          } else { throw RemoteChannelError.invalidInput }
        } catch {
          let message = (error as? PhoneAgentRequestError)?.errorDescription
            ?? "Could not confirm this request. Check the connection and the agent's activity."
          reply(FlutterError(code: "request_unavailable", message: message, details: nil))
        }
      }
    case "askAI":
      guard args["context"] as? String == contextID, let login = accountLogin, let asked = args["ask"] as? [String: Any],
            let json = try? JSONSerialization.data(withJSONObject: asked),
            let ask = try? JSONDecoder().decode(RemoteAIAsk.self, from: json) else {
        reply(FlutterError(code: "context_changed", message: nil, details: nil)); return
      }
      Task {
        do { reply(try await login.askAI(ask)) } catch {
          reply(FlutterError(code: (error as? RemoteStationRefusal)?.code ?? "unavailable", message: nil, details: nil))
        }
      }
    case "checkTask":
      guard args["context"] as? String == contextID, let login = accountLogin, let task = args["task"] as? String,
            let language = args["language"] as? String else {
        reply(FlutterError(code: "context_changed", message: nil, details: nil)); return
      }
      Task {
        do { reply(try await login.checkTask(task, language: language, everyHours: args["everyHours"] as? Int).row) } catch {
          reply(FlutterError(code: (error as? RemoteStationRefusal)?.code ?? "unavailable", message: nil, details: nil))
        }
      }
    case "talkRepo":
      reply((args["host"] as? String).flatMap { host in
        (args["folder"] as? String).flatMap { accountLogin?.seenRepos.repo(of: $0, on: host) }
      })
    case "offersTalk":
      Task {
        do { reply(try await accountLogin?.offersTalk() == true) } catch { refuseTalk(error, reply: reply) }
      }
    case "startTalk":
      guard args["context"] as? String == contextID, let login = accountLogin, let id = args["id"] as? Int,
            let target = args["target"] as? [String: Any], let about = args["about"] as? [String: String] else {
        refuseTalk(AgentTalkChat.Refused(), reply: reply); return
      }
      guard !isAway else { reply(FlutterError(code: "talk_refused", message: RemoteTalk.problem(""), details: nil)); return }
      do {
        let voice = PhoneTalkVoice()
        discussion.start(id, about: try discussed(target, about), agents: args["agents"] as? [[String: Any]] ?? [], voice: voice, pictures: voice,
          link: try login.talkLink(), rooms: try login.talkRooms(voice: voice), language: args["language"] as? String ?? "en")
        reply(nil)
      } catch { refuseTalk(error, reply: reply) }
    case "showCommands", "hideCommands", "typeCommand", "askCommand", "askInChat", "confirmCommand", "cancelCommand", "turnCommandsOff",
         "stopCommand", "commandAppeared", "commandMessage", "commandText":
      commandCall(call.method, args, reply: reply)
    case "endTalk":
      discussion.end()
      reply(nil)
    case "muteTalk":
      discussion.setMuted(args["muted"] as? Bool == true)
      reply(nil)
    case "sendTalkCard":
      discussion.sendCard()
      reply(nil)
    case "editTalkCard":
      discussion.edit(args["text"] as? String)
      reply(nil)
    case "dropTalkCard":
      discussion.dropCard()
      reply(nil)
    case "useTalkCanvas":
      discussion.usesCanvas()
      reply(nil)
    case "leaveOutTalkCanvas":
      discussion.leaveOutCanvas()
      reply(nil)
    case "tellTalkAgents":
      discussion.tellAgents(args["agents"] as? [[String: Any]] ?? [])
      reply(nil)
    case "switchTalk":
      discussion.switchTo(args["target"] as? [String: Any] ?? [:])
      reply(nil)
    case "rememberTalk":
      discussion.remember(args["rounds"] as? [[String: String]] ?? [])
      reply(nil)
    case "allowTalkChat":
      discussion.allowChat(args["allowed"] as? Bool == true)
      reply(nil)
    case "addTalkPeople":
      discussion.addPeople()
      reply(nil)
    case "takeOutOfTalk":
      if let person = args["person"] as? Int { discussion.takeOut(person) }
      reply(nil)
    case "hearInTalk":
      discussion.letHear(args["person"] as? Int)
      reply(nil)
    case "refuseTalkWish":
      if let person = args["person"] as? Int { discussion.notNow(person) }
      reply(nil)
    case "turnTalkLinkOff":
      discussion.turnLinkOff()
      reply(nil)
    case "bringVoiceAIBack":
      discussion.bringVoiceAIBack()
      reply(nil)
    case "drawTogether":
      discussion.drawTogether()
      reply(nil)
    case "drawAlone":
      discussion.drawAlone()
      reply(nil)
    case "shareTalkScreen":
      discussion.shareScreen()
      reply(nil)
    case "stopTalkScreen":
      discussion.stopScreen()
      reply(nil)
    case "sessionName": reply(UserDefaults.standard.string(forKey: Self.sessionName))
    case "findSession", "endFoundSession", "startSession", "endSession", "leaveSession", "muteSession", "addSessionPeople",
         "turnSessionLinkOff", "takeOutOfSession", "askInSession", "shareSessionScreen", "stopSessionScreen":
      sessionCall(call.method, args, reply: reply)
    case "pickFiles":
      let context = contextID
      guard args["context"] as? String == context, let source = args["source"] as? String, let presenter = foregroundPresenter() else {
        reply(FlutterError(code: "context_changed", message: "Open the chat again.", details: nil)); return
      }
      Task {
        do {
          reply(keepFiles(try await filePicker.pick(source, from: presenter), context))
        } catch { reply(FlutterError(code: "files_unavailable", message: error.localizedDescription, details: nil)) }
      }
    case "addFile":
      let context = contextID
      guard args["context"] as? String == context, let name = args["name"] as? String, let bytes = args["bytes"] as? FlutterStandardTypedData else {
        reply(FlutterError(code: "context_changed", message: "Open the chat again.", details: nil)); return
      }
      Task { reply(keepFiles([await filePicker.add(bytes.data, name: name)], context)) }
    case "canPasteFiles": reply(filePicker.canPaste)
    case "openFile":
      guard let id = args["id"] as? String, let presenter = foregroundPresenter() else { reply(nil); return }
      let gone = FlutterError(code: "file_unavailable", message: "Original file not found", details: nil)
      reply(PhoneFilePreview.open(id, from: presenter) ? nil : gone)
    case "getFile":
      let row = args["target"] as? [String: Any] ?? [:], agents = connection(row["host"])
      guard let file = (args["file"] as? [String: Any]).flatMap(AgentChatFile.init),
            let target = AtemSessionTarget(row, account: agents?.host.account_id) else {
        reply(ChatFileFetcher.Outcome.notFound.rawValue); return
      }
      fileSender.fetcher.get(file, from: target, through: agents?.sessionClient) { reply($0.rawValue) }
    case "stopFile":
      fileSender.fetcher.stop()
      reply(nil)
    case "dropFiles":
      dropFiles(args["ids"] as? [String] ?? [])
      reply(nil)
    case "cancelFiles":
      guard let id = args["requestId"] as? String else { reply(nil); return }
      guard let message = fileSender.cancel(id, through: fileClient(id)) else {
        // It waits on its host, which says whether it still has it. Then it comes back by itself.
        let request = fileSender.messages.first { $0.id == id }?.requestID ?? id
        fileSender.askBack(request, through: agents.lazy.compactMap(\.sessionClient).first { $0.keptMessage(request) != nil })
        showFiles()
        reply(nil); return
      }
      for file in message.files { pickedFiles[file.id] = file }
      showFiles()
      reply(["text": message.text, "files": message.files.map(\.presentation)])
    case "retryFiles":
      if let id = args["requestId"] as? String {
        fileSender.retry(id, takeover: args["takeover"] as? Bool == true, through: fileClient(id))
        showFiles()
      }
      reply(nil)
    case "share":
      guard let text = args["text"] as? String else { reply(nil); return }
      share(text, reply: reply)
    case "savePicture":
      guard let bytes = args["bytes"] as? FlutterStandardTypedData, let name = args["name"] as? String else { reply(nil); return }
      let file = FileManager.default.temporaryDirectory.appendingPathComponent((name as NSString).lastPathComponent)
      do { try bytes.data.write(to: file) } catch {
        reply(FlutterError(code: "share_unavailable", message: nil, details: nil)); return
      }
      share(file, reply: reply)
    case "speak":
      guard let text = args["text"] as? String, let language = args["language"] as? String, let speed = args["speed"] as? Double else {
        reply(FlutterError(code: "unavailable", message: nil, details: nil)); return
      }
      readAloud.speak(text, language: language, speed: speed, reply: reply)
    case "stopSpeaking":
      readAloud.stop()
      reply(nil)
    case "folder":
      guard let name = args["name"] as? String, ["speech", "earlier"].contains(name) else {
        reply(FlutterError(code: "unavailable", message: nil, details: nil)); return
      }
      do {
        var folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
          .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The model can be downloaded again, and one's messages stay on this phone.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        reply(folder.path)
      } catch { reply(FlutterError(code: "unavailable", message: nil, details: nil)) }
    case "keepAwake":
      UIApplication.shared.isIdleTimerDisabled = args["on"] as? Bool == true
      reply(nil)
    case "repoKey":
      reply((args["remote"] as? String).flatMap(RemoteGroupRepo.key))
    case "groupActivity", "sendWorkRequest":
      guard args["context"] as? String == contextID, let owner = accountLogin?.subject, args["account"] as? String == owner,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
      }
      let failed = { (error: RemoteHostReadError) in
        let failure = RemoteHostItems.failure(error)
        reply(FlutterError(code: failure.code, message: failure.message, details: nil))
      }
      guard let agents = connection(args["host"]), agents.owner == owner, agents.online else {
        otherHostActivity(call.method, args, reply: reply); return
      }
      if call.method == "groupActivity" {
        guard let group = args["group"] as? String, let after = PhoneAgentWorkspace.counter(args["after"]) else {
          failed(.unavailable); return
        }
        agents.groupActivity(group: group, after: after) { answer in
          switch answer {
          case .success(let page): reply(page.presentation)
          case .failure(let error): failed(error)
          }
        }
      } else {
        guard let id = args["id"] as? String, let request = args["request"] as? String else { failed(.unavailable); return }
        agents.sendWorkRequest(request, id: id) { answer in
          if case .failure(let error) = answer { failed(error) } else { reply(nil) }
        }
      }
    case "schedule", "saveSchedule", "actOnSchedule":
      guard args["context"] as? String == contextID, let owner = accountLogin?.subject, args["account"] as? String == owner,
            let agents = connection(args["host"]), agents.owner == owner,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Reconnect to the host to continue.", details: nil)); return
      }
      Task {
        do { reply(try await agents.schedule(call.method, args)) } catch {
          let failure = RemoteHostItems.scheduleFailure(error as? RemoteHostReadError ?? .unavailable)
          reply(FlutterError(code: failure.code, message: failure.message, details: nil))
        }
      }
    case "scopedItems", "saveScopedItem", "finishCredentials", "startCredentialsOver":
      guard args["context"] as? String == contextID, listEraBegun, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
      }
      let epoch = contextID
      let current = { [weak self, weak login] () -> Bool in
        guard let self, let login else { return false }
        return self.contextID == epoch && self.accountLogin === login && login.subject == owner
          && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
      }
      Task { [weak self] in
        do {
          guard let self else { throw AccountLoginError.changed }
          let device = try self.activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
          func work(_ store: some RemoteScopedStore) async throws -> [String: Any]? {
            if call.method == "scopedItems" { return try await RemotePhoneCredentialPage.items(args["kind"], in: store) }
            try await RemotePhoneCredentialPage.save(args["change"], in: store)
            return nil
          }
          if call.method == "finishCredentials" || call.method == "startCredentialsOver" {
            if call.method == "finishCredentials" { try await device.finishCredentials(current: current) }
            else { try await device.startCredentialsOver(current: current) }
            guard current() else { throw AccountLoginError.changed }
            reply(nil)
            return
          }
          let kind = args["kind"] ?? ((args["change"] as? [String: Any])?["item"] as? [String: Any])?["kind"]
          let answer: [String: Any]?
          if kind as? String == "credential" {
            // A host paired here whose certificate the Station lacks gets it before the list is read.
            if call.method == "scopedItems" { await device.offerHostCertificates() }
            // The signer shows its own summary of the change, so the page's `reason` isn't used.
            answer = try await device.withCredentials(current: current) { try await work($0) }
          } else {
            answer = try await work(device.rows(current: current, name: { self.name(of: $0) }))
          }
          guard current() else { throw AccountLoginError.changed }
          reply(answer)
        } catch {
          let failure = RemotePhoneCredentialPage.failure(error)
          reply(FlutterError(code: failure.code, message: failure.message, details: nil))
        }
      }
    case "accountGroups", "setAccountGroup", "removeAccountGroup":
      let saving = call.method != "accountGroups"
      guard enrollmentAvailable, enrollment == nil, args["context"] as? String == contextID, let login = accountLogin,
            let owner = login.subject, args["account"] as? String == owner,
            UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
      }
      let epoch = contextID, generation = homeGeneration
      let current = { [weak self, weak login] () -> Bool in
        guard let self, let login else { return false }
        return self.homeGeneration == generation && self.contextID == epoch && self.accountLogin === login
          && login.subject == owner && self.enrollment == nil
          && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
      }
      Task { [weak self] in
        do {
          guard let self else { throw AccountLoginError.changed }
          let device = try self.activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
          var answer: [String: Any]?
          if saving {
            guard let reason = args["reason"] as? String, let revision = args["revision"] as? String else {
              throw RemoteChannelError.invalidInput
            }
            // Signing moves the list's head, also when the save then stops: the other pages read it again.
            defer { if self.accountLogin === login { self.publish() } }
            let credentials = RemotePhoneCredentialFollow(current: current)
            let confirm = { await self.confirmManagerAction(reason, current: current) }
            if call.method == "removeAccountGroup" {
              guard let id = args["id"] as? String, let moveToGlobal = args["moveToGlobal"] as? Bool else {
                throw RemoteChannelError.invalidInput
              }
              try await device.removeAccountGroup(id, revision: revision, moveToGlobal: moveToGlobal, current: current,
                credentials: credentials, confirm: confirm)
              try credentials.check("The group was deleted.")
            } else {
              try await device.setAccountGroup(args["group"], revision: revision, current: current,
                credentials: credentials, confirm: confirm)
              try credentials.check("The group was saved.")
            }
          } else {
            answer = try await device.accountGroups(current: current)
          }
          guard current() else { throw AccountLoginError.changed }
          reply(answer)
        } catch {
          let failure = RemotePhoneGroupPage.failure(self?.named(error) ?? error)
          reply(FlutterError(code: failure.code, message: failure.message, details: nil))
        }
      }
    case "accountConnections", "saveAccountConnections":
      guard args["context"] as? String == contextID, listEraBegun, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
      }
      let epoch = contextID
      let current = { [weak self, weak login] () -> Bool in
        guard let self, let login else { return false }
        return self.contextID == epoch && self.accountLogin === login && login.subject == owner
          && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
      }
      Task { [weak self] in
        do {
          guard let self else { throw AccountLoginError.changed }
          let page = try await RemotePhoneConnectionPage(login.agoraPortal(for: owner))
          guard current() else { throw AccountLoginError.changed }
          let device = try self.activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
          // The signer shows its own summary of the change, so the page's `reason` isn't used.
          let answer: [String: Any]? = try await device.withCredentials(current: current) { store in
            if call.method == "accountConnections" {
              var answer = try await page.read(in: store)
              answer["hostDefaults"] = self.custody?.hostDefaults
              return answer
            }
            try await page.save(args["connections"], names: args["names"], revision: args["revision"], in: store)
            return nil
          }
          guard current() else { throw AccountLoginError.changed }
          reply(answer)
        } catch {
          let failure = RemotePhoneConnectionPage.failure(error)
          reply(FlutterError(code: failure.code, message: failure.message, details: nil))
        }
      }
    case "agentTools", "saveAgentTools", "mcpServers", "saveMcpServer", "changeMcpKey", "deleteMcpServer":
      guard args["context"] as? String == contextID, listEraBegun, let login = accountLogin, let owner = login.subject,
            args["account"] as? String == owner, UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable else {
        reply(FlutterError(code: "context_changed", message: "Open the page again.", details: nil)); return
      }
      let epoch = contextID
      let current = { [weak self, weak login] () -> Bool in
        guard let self, let login else { return false }
        return self.contextID == epoch && self.accountLogin === login && login.subject == owner
          && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
      }
      Task { [weak self] in
        do {
          guard let self else { throw AccountLoginError.changed }
          let device = try self.activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true)
          var answer = try await device.withCredentials(current: current) { store in
            try await RemotePhoneAgentToolsPage.answer(call.method, args, in: store)
          }
          if call.method == "agentTools" { answer?["hosts"] = self.custody?.hostTools ?? [:] }
          guard current() else { throw AccountLoginError.changed }
          reply(answer)
        } catch {
          let failure = RemotePhoneAgentToolsPage.failure(error)
          reply(FlutterError(code: failure.code, message: failure.message, details: failure.details))
        }
      }
    case "readMcpSettings":
      reply((try? RemotePhoneAgentToolsPage.pasted(args["text"])) ?? ["servers": [Any]()])
    default:
      reply(FlutterError(code: "not_authenticated", message: "Sign in and verify this device before connecting to an Atem.", details: nil))
    }
  }

  private enum Destination: Equatable {
    case setup, pairHost, inviteDevice, managerAccess, managerRequests(String), recoveryKit(String, String?)
  }

  /// A short reason for a check that the screen retries; never the raw error.
  /// The Station transport folds 409, 410, 429 and 5xx replies into `.unavailable`.
  private static func verifierFailureText(_ error: Error) -> String {
    if let code = (error as? URLError)?.code, code != .cancelled { return "Can't reach the Station. Check the connection." }
    let login = error as? AccountLoginError, station = error as? RemoteRecoveryTransportError
    if login == .signInRequired || station == .authenticationRequired { return "Sign in to Agora.Build again." }
    if login == .unavailable { return "Can't reach Agora.Build sign-in. Check the connection." }
    if login == .storage { return "Unlock this phone to continue." }
    if error as? RemoteRecoveryError == .busy { return "Another account task is running." }
    switch station {
    case .accessDenied?, .permissionRequired?, .registrationRequired?: return "The Station refused this sign-in."
    case .unavailable?, .recordNotFound?: return "The Station is unavailable right now."
    case .invalidResponse?: return "The Station's reply could not be verified."
    default: return "The check failed."
    }
  }

  private func activeApplicant(_ owner: String) -> RemotePhoneEnrollment? {
    if let enrollment, enrollment.isCurrent { return enrollment.applicant }
    if homeOwner == owner, let homeApplicant { return homeApplicant }
    if agents.first?.owner == owner, let agentApplicant { return agentApplicant }
    if let managerKeys, managerKeys.owner == owner { return managerKeys.applicant }
    // A phone that isn't a manager keeps none: share the one a running check or the closing setup screen still uses.
    guard let accountLogin, accountLogin.subject == owner else { return nil }
    return accountLogin.openEnrollment
  }

  @objc private func forgetManagerKeysAnswer() { managerKeysAsked = false }

  /// A manager phone without the account keys reads what another manager sent it and takes them, with no screen.
  /// Before it first accepts a handoff the owner confirms, as on the manager access screen: asked once each time
  /// the app is opened.
  private func takeManagerKeys(login: MobileAccountLogin, owner: String, reply: @escaping FlutterResult) {
    guard enrollmentAvailable, enrollment == nil, managerKeys == nil, !pairingVisible, !changingServer, !login.authorizing,
          UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
          let applicant = try? activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: true),
          let waiting = try? applicant.managerActivation(in: applicant.localMembership()),
          waiting == .waitingForHandoff || waiting == .staleHandoff else { reply(nil); return }
    let epoch = contextID
    let current = { [weak self, weak login] () -> Bool in
      guard let self, let login else { return false }
      return self.contextID == epoch && self.accountLogin === login && login.subject == owner && self.enrollment == nil
        && UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
    }
    managerKeys = (owner, applicant)
    Task { [weak self] in
      let activation = try? await applicant.activateManager(current: current) { _ in
        guard let self, !self.managerKeysAsked else { return false }
        let answer = await self.askOwner("Accept manager access for this device.", current: current)
        // A prompt that couldn't show is asked again; the owner's own answer stands until the app is reopened.
        if answer != .unavailable { self.managerKeysAsked = true }
        return answer == .allowed
      }
      guard let self else { reply(nil); return }
      if current(), let activation, activation != waiting {
        if activation == .ready, (try? applicant.hasManagerSetup()) == true {
          self.homeApplicant = applicant
          self.homeOwner = owner
        }
        // Still the active applicant while the snapshot reads, so no second one is opened beside it.
        self.publish()
        if activation == .ready { self.custody?.receiveBridge() }
      }
      self.managerKeys = nil
      reply(nil)
    }
  }

  private func connection(_ host: Any?) -> PhoneAgentWorkspace? {
    guard let host = host as? String else { return nil }
    return agents.first { $0.host.atem_device_id == host }
  }

  /// An agent's chat, and its canvas on Flutter's side, for a discussion about them.
  private func discussed(_ target: [String: Any], _ about: [String: String]) throws -> PhoneTalk.Chat {
    guard let agents = connection(target["host"]), let talkAsks else { throw AgentTalkChat.Refused() }
    let context = RemoteTalkContext(agent: about["agent"] ?? "", chat: about["chat"] ?? "", group: nil, repo: about["repo"],
      host: about["host"] ?? "", status: "", messages: [])
    let host = target["host"]
    let chat = try agents.discussed(target, context) { [weak self] in self?.connection(host) }
    return .init(target: target, chat: chat, canvas: .init(of: target, in: talkAsks) { [weak self] text, ids in
      let message = try chat.send(text, files: ids.compactMap { self?.pickedFiles[$0] })
      for id in ids { self?.pickedFiles[id] = nil }
      return message
    })
  }

  private func refuseTalk(_ error: Error, reply: FlutterResult) {
    let why = (error as? AgentTalkChat.Refused)?.errorDescription ?? RemoteTalk.problem(RemoteTalkSocket.code(error))
    reply(FlutterError(code: "talk_refused", message: why, details: nil))
  }

  private func newFileSender() -> ChatFileSender {
    let sender = ChatFileSender()
    var shown: [ChatFileSender.Message.Shown] = []
    sender.onChange = { [weak self, weak sender] in
      guard let self, let sender else { return }
      fileProgress.show(sender.messages)
      let next = sender.messages.map(\.shown)
      guard next != shown else { return }
      shown = next
      scheduleAgentUpdate(agentGeneration)
    }
    comingFile = sender.fetcher.$shown.sink { [fileProgress] in fileProgress.show($0) }
    sender.fetcher.pictured = { [weak self] _ in
      guard let self else { return }
      scheduleAgentUpdate(agentGeneration)
    }
    return sender
  }

  /// The connection to the host of a message with files.
  private func fileClient(_ id: String) -> AtemSessionClient? {
    connection(fileSender.messages.first { $0.id == id }?.target.atem_device_id)?.sessionClient
  }

  /// The owner's own step shows before its answer.
  private func showFiles() {
    discussion.refresh()
    show()
  }

  /// Keeps the files for the message being written, and tells Flutter of them and of why others can't be sent.
  private func keepFiles(_ picked: [Result<ChatFileDraft, Error>], _ context: String) -> [[String: Any]] {
    let files = picked.compactMap { try? $0.get() }
    for file in files { pickedFiles[file.id] = file }
    // Another account's message has no use for them.
    guard context == contextID else { dropFiles(files.map(\.id)); return [] }
    return picked.map { one in
      switch one {
      case .success(let file): return file.presentation
      case .failure(let error): return ["name": "", "refusal": error.localizedDescription]
      }
    }
  }

  private func dropFiles(_ ids: [String]) {
    for file in ids.compactMap({ pickedFiles.removeValue(forKey: $0) }) { file.discard() }
  }

  private func used(_ workspace: PhoneAgentWorkspace) {
    guard let index = agents.firstIndex(where: { $0 === workspace }) else { return }
    agents.append(agents.remove(at: index))
  }

  private func closeAgents(_ workspace: PhoneAgentWorkspace) {
    workspace.close()
    agents.removeAll { $0 === workspace }
    if agents.isEmpty { disconnectAgents() }
  }

  private func disconnectAgents() {
    agentGeneration = UUID()
    agentUpdate?.cancel()
    agentUpdate = nil
    for workspace in agents { workspace.close() }
    agents = []
    agentJournal = nil
    agentApplicant = nil
  }

  private func sharedJournal(_ log: MembershipLog, _ device: String) throws -> AtemSessionJournal {
    let scope = [log.accountId(), log.genesisHash(), device].joined(separator: "\n")
    if let agentJournal, agentJournal.scope == scope, !agentJournal.journal.loadFailed { return agentJournal.journal }
    let journal = try PhoneAgentWorkspace.protectedJournal(log, device)
    agentJournal = (scope, journal)
    return journal
  }

  private func scheduleAgentUpdate(_ generation: UUID) {
    guard agentGeneration == generation, agentUpdate == nil else { return }
    agentUpdate = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      guard let self, agentGeneration == generation else { return }
      agentUpdate = nil
      discussion.refresh()
      show()
    }
  }

  private func presentEnrollment(_ reply: @escaping FlutterResult, destination: Destination) {
    guard enrollmentAvailable, let login = accountLogin, let owner = login.subject else {
      reply(FlutterError(code: "enrollment_not_ready", message: "Device setup is unavailable in this build.", details: nil))
      return
    }
    guard enrollment == nil, let scene = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
      let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController,
      root.presentedViewController == nil else {
      reply(FlutterError(code: "enrollment_busy", message: "Return to Astation to open device setup.", details: nil))
      return
    }
    do {
      let context = contextID
      let applicant = try activeApplicant(owner) ?? login.phoneEnrollment(existingOnly: destination != .setup)
      disconnectAgents()
      let current = { [weak self, weak login] in
        guard let self, let login else { return false }
        return self.contextID == context && self.accountLogin === login && login.subject == owner
      }
      let screen = PhoneEnrollmentViewController(applicant: applicant, owner: owner, current: current)
      screen.enrollmentChanged = { [weak self] in if current() { self?.publish() } }
      let navigation = PhoneSetupNavigationController(rootViewController: screen)
      PhonePageStyle.sheet(navigation)
      let pairing = destination == .pairHost ? PhoneHostPairingViewController(applicant: applicant, current: current) : nil
      if destination != .setup {
        guard try applicant.hasEnrollmentCheckpoint() else {
          publish()
          throw RemoteRecoveryError.notCommitted
        }
        if let pairing {
          guard try applicant.canPairHost() else { throw RemoteRecoveryError.requiresReview }
          suspendHome()
          pairingVisible = true
          navigation.setViewControllers([screen, pairing], animated: false)
          navigation.sheetPresentationController?.detents = [.medium(), .large()]
        } else if case .recoveryKit(let genesis, let kid) = destination {
          let log = try applicant.localMembership()
          guard log.genesisHash() == genesis else { throw RemoteRecoveryError.kitNotCurrent }
          if let kid {
            guard applicant.currentKeyID() == kid else { throw RemoteRecoveryError.requiresReview }
          } else {
            guard try applicant.canExportRecoveryKit(in: log) else { throw RemoteRecoveryError.kitNotCurrent }
          }
          screen.recoveryKitGenesis = genesis
          screen.encryptionKeyID = kid
          screen.recoveryKeyShown = { [weak self] in self?.publish() }
        } else if destination == .managerAccess {
          let access = PhoneManagerAccessViewController(applicant: applicant, current: current)
          access.onActivation = { [weak self] in
            guard current() else { return }
            self?.publish()
            self?.custody?.receiveBridge()
          }
          navigation.setViewControllers([screen, access], animated: false)
        } else if case .managerRequests(let request) = destination {
          guard try applicant.trustedDevices() != nil else { throw RemoteRecoveryError.requiresReview }
          let review = PhoneManagerReviewViewController(applicant: applicant, request: request, current: current)
          review.onDecision = { [weak self] in
            guard current() else { return }
            self?.managerNotices?.notices.refresh()
          }
          navigation.setViewControllers([screen, review], animated: false)
        } else if destination == .inviteDevice {
          guard try applicant.canInviteDevice() else { throw RemoteRecoveryError.requiresReview }
          let manager = try applicant.deviceInvitations()
          navigation.setViewControllers([screen, PhoneDeviceInvitationViewController(manager: manager, current: current)], animated: false)
        }
      }
      enrollment = screen
      updatePresencePolling()
      navigation.onPairing = { [weak self] visible in
        guard let self, current() else { return }
        self.pairingVisible = visible
        if visible { self.suspendHome() } else { self.resumeHome() }
      }
      navigation.delegate = navigation
      navigation.onClose = { [weak self, weak screen] in
        // Pairing answers once its screen is gone: with the host it paired, or none.
        defer { if let pairing { reply(current() ? pairing.pairedHost : nil) } }
        guard let self, self.enrollment === screen else { return }
        self.enrollment = nil
        self.pairingVisible = false
        if current(), (try? applicant.hasManagerSetup()) == true {
          self.homeApplicant = applicant
          self.homeOwner = owner
        }
        self.publish()
      }
      root.present(navigation, animated: true) {
        if case .recoveryKit = destination { screen.showSavedKit() }
        if pairing == nil { reply(nil) }
      }
    } catch {
      reply(FlutterError(code: "enrollment_unavailable", message: error.localizedDescription, details: nil))
    }
  }

  /// Saves the owner's name (empty restores the phone's own) and registers it with Station again.
  private func renameDevice(_ input: String) -> FlutterError? {
    if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      UserDefaults.standard.removeObject(forKey: RemotePhoneName.defaultsKey)
    } else if let name = RemotePhoneName.checked(input) {
      UserDefaults.standard.set(name, forKey: RemotePhoneName.defaultsKey)
    } else {
      return FlutterError(code: "invalid_name",
        message: "Use a shorter name, without tabs, line breaks or other control characters.", details: nil)
    }
    if homeTask != nil {
      homeLink = UUID()
      homeTask?.cancel()
      homeTask = nil
      resumeHome()
    }
    return nil
  }

  private static func offerPresentation(_ status: RemotePhoneManagerOfferStatus) -> [String: Any] {
    switch status {
    case .none: return ["state": "none"]
    case .waiting(let device, let expires): return ["state": "waiting", "device": device, "expires": Int(expires)]
    case .added(let device): return ["state": "added", "device": device]
    case .declined(let device): return ["state": "declined", "device": device]
    case .withdrawn(let device): return ["state": "withdrawn", "device": device]
    case .expired(let device): return ["state": "expired", "device": device]
    case .changed(let device): return ["state": "changed", "device": device]
    }
  }

  /// A device check's refusal (designs/groups §5.2), with the names this phone shows in place of the ids.
  private func named(_ error: Error) -> Error {
    guard let blocker = error as? RemoteDeviceCheck.Blocker else { return error }
    return blocker.named { self.name(of: $0) }
  }

  /// The name this phone shows for a host or a device; nil when it has none.
  private func name(of id: String) -> String? {
    HostNameCache().name(for: id).map(HostDisplayName.isolated) ?? stationDevices[id]?.name
  }

  @discardableResult
  private func accountOperation(reply: @escaping FlutterResult, reset: Bool = false, accountSelection: Bool = false,
                                operation: @escaping (MobileAccountLogin) async throws -> Any?) -> Task<Void, Never>? {
    guard let login = accountLogin else {
      reply(FlutterError(code: "account_unavailable", message: "Account sign-in is unavailable.", details: nil)); return nil
    }
    return Task {
      let previous = login.subject
      do {
        let result = try await operation(login)
        guard accountLogin === login else { throw AccountLoginError.changed }
        if let previous, login.subject != previous { ChatPictures.removeOriginals() }
        notice = nil; publish(reset: reset && (!accountSelection || login.subject != previous)); reply(result)
      } catch {
        if accountSelection, accountLogin === login, error as? AccountLoginError == .cancelled {
          notice = nil; publish(); reply(nil); return
        }
        let error = named(error)
        if accountLogin === login { notice = error.localizedDescription; publish(reset: accountSelection && login.subject == nil) }
        reply(FlutterError(code: "account_error", message: error.localizedDescription, details: nil))
      }
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events; events(snapshot()); return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

private final class PhoneSetupNavigationController: UINavigationController, UINavigationControllerDelegate {
  var onClose: (() -> Void)?
  var onPairing: ((Bool) -> Void)?

  func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController,
                            animated: Bool) {
    if viewController is PhoneHostPairingViewController { onPairing?(true) }
  }

  func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController,
                            animated: Bool) {
    onPairing?(viewController is PhoneHostPairingViewController)
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || presentingViewController == nil {
      let finished = onClose
      onClose = nil
      finished?()
    }
  }
}

extension RemoteTaskCheck {
  /// As Flutter reads it.
  var row: [String: Any] { ["verdict": verdict.rawValue, "question": question ?? "", "texts": texts] }
}
