import Flutter
import LocalAuthentication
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
    workspace = MobileWorkspaceBridge(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

@MainActor
private final class MobileWorkspaceBridge: NSObject, FlutterStreamHandler {
  private var contextID = UUID().uuidString
  private var revision: Int64 = 0
  private var sink: FlutterEventSink?
  private var environment: String
  private let developmentBuild: Bool
  private var accountLogin: MobileAccountLogin?
  private var notice: String?
  private weak var enrollment: PhoneEnrollmentViewController?
  private var homeApplicant: RemotePhoneEnrollment?
  private var homeOwner: String?
  private var pairingVisible = false
  private var homeTask: Task<Void, Never>?
  private var homeGeneration = UUID()
  private var unlockPrompt: LAContext?

  private var enrollmentAvailable: Bool {
    developmentBuild && environment == "development" && accountLogin?.subject != nil
      && ProcessInfo.processInfo.arguments.contains("--astation-dev-phone-enrollment")
  }

  init(messenger: FlutterBinaryMessenger) {
    #if DEBUG
    developmentBuild = true
    environment = UserDefaults.standard.string(forKey: "mobile.environment") ?? "development"
    #else
    developmentBuild = false
    environment = "production"
    #endif
    super.init()
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(suspendHome), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(suspendHome), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(resumeHome), name: UIApplication.didBecomeActiveNotification, object: nil)
    accountLogin = try? MobileAccountLogin(development: environment == "development")
    uniffiEnsureAtemClientFfiInitialized()
    let methods = FlutterMethodChannel(name: "build.agora.astation/mobile.v1", binaryMessenger: messenger)
    methods.setMethodCallHandler { [weak self] call, reply in self?.handle(call, reply: reply) }
    FlutterEventChannel(name: "build.agora.astation/workspace.v1", binaryMessenger: messenger).setStreamHandler(self)
    Task { [weak self] in
      guard let self, let login = self.accountLogin else { return }
      do { try await login.restore() }
      catch { if self.accountLogin === login { self.notice = error.localizedDescription } }
      if self.accountLogin === login { self.publish(reset: true) }
    }
  }

  private func snapshot() -> [String: Any] {
    var access = "notEnrolled"
    var canPair = false
    var hosts: [[String: String]] = []
    var status = notice
    if enrollmentAvailable, let login = accountLogin, let owner = login.subject {
      do {
        // The presented applicant already holds the protected store lock.
        let applicant = enrollment.flatMap { $0.isCurrent ? $0.applicant : nil } ?? (homeOwner == owner ? homeApplicant : nil)
        let state = try applicant?.setupState() ?? RemotePhoneEnrollment.setupState(
          issuer: login.configuration.issuer, owner: owner, station: login.configuration.resource)
        access = state.rawValue
        if state == .enrolled {
          let device = try applicant ?? login.phoneEnrollment()
          canPair = try device.canPairHost()
          hosts = try device.savedHosts().map {
            ["id": $0.atem_device_id, "name": $0.atem_device_id, "platform": "Atem host"]
          }
        }
      } catch {
        access = "unavailable"
        status = error.localizedDescription
      }
    }
    if status == nil && access == "notEnrolled" { status = "Verify this device before connecting to your agents." }
    return ["bridgeVersion": 1, "context": contextID, "revision": revision,
     "environment": environment,
     "account": accountLogin?.subject.map { ["id": $0, "name": "Agora.Build account"] } as Any? ?? NSNull(),
     "access": access,
     "deviceName": UIDevice.current.model, "deviceId": "", "loginAvailable": accountLogin != nil,
     "enrollmentAvailable": enrollmentAvailable, "hostPairingAvailable": canPair,
     "hosts": hosts, "agents": [], "approvals": [], "profiles": [], "conversations": [], "rules": [],
     "notice": status as Any? ?? NSNull()]
  }

  private func publish(reset: Bool = false) {
    if reset || (homeOwner != nil && homeOwner != accountLogin?.subject) {
      suspendHome()
      homeApplicant = nil
      homeOwner = nil
      contextID = UUID().uuidString
    }
    resumeHome()
    revision += 1
    sink?(snapshot())
  }

  @objc private func suspendHome() {
    homeGeneration = UUID()
    homeTask?.cancel()
    homeTask = nil
    unlockPrompt?.invalidate()
    unlockPrompt = nil
  }

  @objc private func resumeHome() {
    guard homeTask == nil, !pairingVisible, enrollmentAvailable,
          UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
          let login = accountLogin, let owner = login.subject else { return }
    do {
      let applicant: RemotePhoneEnrollment
      if homeOwner == owner, let homeApplicant { applicant = homeApplicant }
      else {
        if let enrollment, enrollment.isCurrent { applicant = enrollment.applicant }
        else {
          guard try RemotePhoneEnrollment.setupState(issuer: login.configuration.issuer, owner: owner,
            station: login.configuration.resource) == .enrolled else { return }
          applicant = try login.phoneEnrollment()
        }
        guard try applicant.hasHomeSetup(), try applicant.hasEnrollmentCheckpoint() else { return }
        homeApplicant = applicant
        homeOwner = owner
      }
      let generation = homeGeneration
      let current = { [weak self, weak login] in
        guard let self, let login else { return false }
        return self.homeGeneration == generation && self.accountLogin === login && login.subject == owner
          && UIApplication.shared.isProtectedDataAvailable
      }
      homeTask = Task { [weak self] in
        defer { if self?.homeGeneration == generation { self?.homeTask = nil } }
        var delay = 1
        while current() && !Task.isCancelled {
          let start = ProcessInfo.processInfo.systemUptime
          do {
            try await applicant.serveHome(label: UIDevice.current.model, current: current, confirm: { [weak self] request in
              guard let self, current(), !Task.isCancelled else { return false }
              let context = LAContext()
              self.unlockPrompt = context
              defer { if self.unlockPrompt === context { self.unlockPrompt = nil } }
              return await withTaskCancellationHandler {
                let allowed = (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                  localizedReason: "Allow " + request.host + " to unlock its Atem credentials?")) == true
                return allowed && current() && !Task.isCancelled
              } onCancel: { context.invalidate() }
            })
          } catch {
            guard current(), !Task.isCancelled else { return }
            if let reason = error as? RemoteDeviceEnrollmentError, reason == .wrongContext { return }
          }
          guard current(), !Task.isCancelled else { return }
          if ProcessInfo.processInfo.systemUptime - start > 30 { delay = 1 }
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
          delay = min(delay * 2, 30)
        }
      }
    } catch { notice = error.localizedDescription }
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "readState": reply(snapshot())
    case "refresh", "setForeground":
      guard call.method != "setForeground" || args["foreground"] as? Bool == true,
            accountLogin?.subject != nil else { reply(nil); return }
      accountOperation(reply: reply) { login in
        try await login.refresh()
        guard self.enrollmentAvailable, let owner = login.subject else { return nil }
        let epoch = self.contextID
        let existing = self.enrollment.flatMap { $0.isCurrent ? $0.applicant : nil }
          ?? (self.homeOwner == owner ? self.homeApplicant : nil)
        let state = try existing?.setupState() ?? RemotePhoneEnrollment.setupState(
          issuer: login.configuration.issuer, owner: owner, station: login.configuration.resource)
        if state == .enrolled {
          let applicant = try existing ?? login.phoneEnrollment()
          do {
            _ = try await applicant.enrolledHosts(current: {
              self.contextID == epoch && self.accountLogin === login && login.subject == owner
            })
          } catch RemoteRecoveryError.busy {
            // An active manager operation is already refreshing this same protected list.
          }
        }
        return nil
      }
    case "signIn":
      accountOperation(reply: reply, reset: true) { try await $0.signIn(); return nil }
    case "signOut":
      suspendHome()
      enrollment?.accountChanged()
      accountOperation(reply: reply, reset: true) { try await $0.signOut(); return nil }
    case "verifyLogin":
      guard developmentBuild else { reply(FlutterMethodNotImplemented); return }
      accountOperation(reply: reply) { try await $0.verifyLogin() }
    case "selectEnvironment":
      guard developmentBuild, let selected = args["environment"] as? String,
            ["development", "production"].contains(selected) else {
        reply(FlutterError(code: "invalid_environment", message: "Server selection is available in development builds.", details: nil))
        return
      }
      suspendHome()
      enrollment?.accountChanged()
      Task {
        do {
          try await accountLogin?.signOut()
          environment = selected
          UserDefaults.standard.set(selected, forKey: "mobile.environment")
          accountLogin = try MobileAccountLogin(development: selected == "development")
          notice = nil
          publish(reset: true); reply(nil)
        } catch { reply(FlutterError(code: "account_error", message: error.localizedDescription, details: nil)) }
      }
    case "openExternal":
      guard let text = args["url"] as? String, let url = URL(string: text),
            url.scheme == "https", let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil else {
        reply(FlutterError(code: "invalid_url", message: "This link cannot be opened safely.", details: nil))
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in
        reply(opened ? nil : FlutterError(code: "browser_unavailable", message: "The browser could not open this link.", details: nil))
      }
    case "enrollDevice": presentEnrollment(reply, destination: .setup)
    case "openDeviceTasks": presentEnrollment(reply, destination: .tasks)
    case "pairHost":
      guard args["context"] as? String == contextID else {
        reply(FlutterError(code: "context_changed", message: "Refresh the account before pairing.", details: nil))
        return
      }
      presentEnrollment(reply, destination: .pairHost)
    default:
      reply(FlutterError(code: "not_authenticated", message: "Sign in and verify this device before connecting to an Atem.", details: nil))
    }
  }

  private enum Destination { case setup, tasks, pairHost }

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
      let applicant = try (homeOwner == owner ? homeApplicant : nil) ?? login.phoneEnrollment()
      let current = { [weak self, weak login] in
        guard let self, let login else { return false }
        return self.contextID == context && self.accountLogin === login && login.subject == owner
      }
      let screen = PhoneEnrollmentViewController(applicant: applicant, owner: owner, current: current)
      screen.enrollmentChanged = { [weak self] in if current() { self?.publish() } }
      let navigation = PhoneSetupNavigationController(rootViewController: screen)
      if destination != .setup {
        guard try applicant.hasEnrollmentCheckpoint() else {
          publish()
          throw RemoteRecoveryError.notCommitted
        }
        if destination == .pairHost {
          guard try applicant.canPairHost() else { throw RemoteRecoveryError.requiresReview }
          suspendHome()
          pairingVisible = true
          navigation.setViewControllers([screen, PhoneHostPairingViewController(applicant: applicant, current: current)], animated: false)
        } else {
          navigation.setViewControllers([screen, PhoneTaskReplyViewController(applicant: applicant, current: current)], animated: false)
        }
      }
      enrollment = screen
      navigation.onPairing = { [weak self] visible in
        guard let self, current() else { return }
        self.pairingVisible = visible
        if visible { self.suspendHome() } else { self.resumeHome() }
      }
      navigation.delegate = navigation
      navigation.onClose = { [weak self, weak screen] in
        guard let self, self.enrollment === screen else { return }
        self.enrollment = nil
        self.pairingVisible = false
        if current(), (try? applicant.hasHomeSetup()) == true {
          self.homeApplicant = applicant
          self.homeOwner = owner
        }
        self.publish()
      }
      root.present(navigation, animated: true) { reply(nil) }
    } catch {
      reply(FlutterError(code: "enrollment_unavailable", message: error.localizedDescription, details: nil))
    }
  }

  private func accountOperation(reply: @escaping FlutterResult, reset: Bool = false,
                                operation: @escaping (MobileAccountLogin) async throws -> Any?) {
    guard let login = accountLogin else {
      reply(FlutterError(code: "account_unavailable", message: "Account sign-in is unavailable.", details: nil)); return
    }
    Task {
      do {
        let result = try await operation(login)
        guard accountLogin === login else { throw AccountLoginError.changed }
        notice = nil; publish(reset: reset); reply(result)
      } catch {
        if accountLogin === login { notice = error.localizedDescription; publish() }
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
