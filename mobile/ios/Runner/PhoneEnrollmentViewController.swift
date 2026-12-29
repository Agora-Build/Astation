import AVFoundation
import AstationRemote
import LocalAuthentication
import SwiftUI
import UIKit

@MainActor
final class PhoneEnrollmentViewController: UIViewController {
  let applicant: RemotePhoneEnrollment
  var isCurrent: Bool { accountCurrent() }
  var enrollmentChanged: (() -> Void)?
  var recoveryKitGenesis: String?
  /// The current kid, when this screen shows the encryption recovery key rather than the Recovery Kit.
  var encryptionKeyID: String?
  var recoveryKeyShown: (() -> Void)?
  private var recoveryTitle: String { encryptionKeyID == nil ? "Recovery Kit" : "Encryption Recovery Key" }
  private let owner: String
  private let accountCurrent: () -> Bool
  private let label = UILabel()
  private let action = UIButton(type: .system)
  private let homeSetup = UIButton(type: .system)
  private let restore = UIButton(type: .system)
  /// The ways to set up a phone that hasn't started yet.
  private let choices = UIStackView()
  private let kitEntry = UITextView()
  private var retryKit: RemoteRecoveryKit?
  private var invitation: RemoteDeviceEnrollmentInvitation?
  private var unavailableRequest: RemoteDeviceEnrollmentRequest?
  private var task: Task<Void, Never>?
  private var auth: LAContext?
  private var backgrounded = false
  private var generation = UUID()

  init(applicant: RemotePhoneEnrollment, owner: String, current: @escaping () -> Bool) {
    self.applicant = applicant
    self.owner = owner
    accountCurrent = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = recoveryKitGenesis == nil ? "Set up this phone" : recoveryTitle
    view.backgroundColor = PhonePageStyle.surface
    PhonePageStyle.text(label)
    PhonePageStyle.primary(action)
    PhonePageStyle.secondary(homeSetup)
    PhonePageStyle.secondary(restore)
    action.addTarget(self, action: #selector(performAction), for: .touchUpInside)
    homeSetup.setTitle("Continue setup", for: .normal)
    homeSetup.addTarget(self, action: #selector(reviewHomeSetup), for: .touchUpInside)
    restore.addTarget(self, action: #selector(restoreManager), for: .touchUpInside)
    for (name, when, chosen) in [
      ("Scan a setup code", "Shown on your Mac or another phone.", #selector(performAction)),
      ("Start with this phone", "Only if this is your first device.", #selector(reviewHomeSetup)),
      ("Use your Recovery Kit", "Only if you've lost all your other devices.", #selector(restoreManager))
    ] {
      let choice = UIButton(type: .system)
      PhonePageStyle.choice(choice, name, when)
      choice.addTarget(self, action: chosen, for: .touchUpInside)
      choices.addArrangedSubview(choice)
    }
    choices.axis = .vertical
    choices.spacing = 10
    PhonePageStyle.box(kitEntry)
    kitEntry.font = PhonePageStyle.font(.mono, 15)
    kitEntry.textColor = PhonePageStyle.ink
    kitEntry.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
    kitEntry.accessibilityLabel = "Recovery Kit"
    kitEntry.autocorrectionType = .no
    kitEntry.autocapitalizationType = .none
    kitEntry.spellCheckingType = .no
    kitEntry.smartDashesType = .no
    kitEntry.smartQuotesType = .no
    kitEntry.isSecureTextEntry = true
    let stack = UIStackView(arrangedSubviews: [label, choices, kitEntry, action, homeSetup, restore])
    stack.axis = .vertical
    stack.spacing = 16
    let entryHeight = kitEntry.heightAnchor.constraint(equalToConstant: 94)
    entryHeight.priority = .defaultHigh
    entryHeight.isActive = true
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)
    ])
    navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(background), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(foreground), name: UIApplication.didBecomeActiveNotification, object: nil)
    resume()
  }

  private func show(_ message: String, button: String? = nil) {
    unavailableRequest = nil
    homeSetup.isHidden = true
    restore.isHidden = true
    kitEntry.isHidden = true
    choices.isHidden = true
    label.text = message
    action.setTitle(button, for: .normal)
    action.isHidden = button == nil
  }

  private func valid(_ id: UUID) -> Bool {
    generation == id && !backgrounded && UIApplication.shared.isProtectedDataAvailable && accountCurrent() && !Task.isCancelled
  }

  private func invalidate() {
    generation = UUID()
    task?.cancel()
    task = nil
    auth?.invalidate()
    auth = nil
    invitation = nil
    unavailableRequest = nil
    retryKit = nil
    kitEntry.text = ""
  }

  @objc private func close() {
    invalidate()
    navigationController?.presentingViewController?.dismiss(animated: true)
  }
  func accountChanged() { close() }
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || navigationController?.isBeingDismissed == true { invalidate() }
  }
  @objc private func background() {
    backgrounded = true
    invalidate()
    view.isHidden = true
    if presentedViewController is UIAlertController || presentedViewController is UIHostingController<PhoneRecoveryKitReview> {
      dismiss(animated: false)
    }
  }
  @objc private func foreground() {
    guard backgrounded else { return }
    backgrounded = false
    view.isHidden = false
    if presentedViewController != nil { dismiss(animated: false) { [weak self] in self?.resume() } }
    else { resume() }
  }

  private func resume() {
    guard accountCurrent() else { show("Sign in to the same Agora.Build account to continue."); return }
    if recoveryKitGenesis != nil {
      show("Confirm your identity to open your \(recoveryTitle).", button: "Show \(recoveryTitle)")
      return
    }
    do {
      if try applicant.hasEnrollmentCheckpoint() {
        show("Device enrollment is saved on this phone.")
      } else if try applicant.hasReplacementRequest() {
        show("Continue recovery on this phone.")
        showRestore("Continue recovery")
      } else if try applicant.hasHomeSetup() {
        show("Finish saving your Recovery Kit.")
        homeSetup.isHidden = false
      } else if let request = try applicant.pendingRequest() {
        try poll(request)
      } else {
        show("")
        choices.isHidden = false
      }
    } catch { show(error.localizedDescription) }
  }

  private func showRestore(_ title: String) {
    restore.setTitle(title, for: .normal)
    restore.isHidden = false
  }

  @objc private func restoreManager() {
    guard task == nil, valid(generation) else { return }
    let id = generation
    do {
      if !(try applicant.hasReplacementRequest()), retryKit == nil {
        if kitEntry.isHidden {
          show("Enter your complete Recovery Kit.")
          kitEntry.isHidden = false
          showRestore("Continue")
          kitEntry.becomeFirstResponder()
          return
        }
        retryKit = try RemoteRecoveryKit(text: kitEntry.text)
      }
    } catch { label.text = error.localizedDescription; return }
    kitEntry.resignFirstResponder()
    kitEntry.text = ""
    show("Contacting one of your Atem hosts to confirm the recovery...")
    task = Task { [weak self] in
      guard let self else { return }
      defer { if generation == id { task = nil; auth = nil } }
      do {
        let result = try await applicant.restoreManager(kit: retryKit, current: { self.valid(id) }) { account in
          let context = LAContext()
          self.auth = context
          return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Add this iPhone or iPad to \(account) with control, manage, and view access.")) == true
        }
        guard valid(id) else { return }
        if try applicant.hasReplacementRequest() { retryKit = nil }
        enrollmentChanged?()
        switch result {
        case .active: resume()
        case .awaitingApproval:
          show("Recovery requested for \(applicant.deviceID). Compare this ID on a trusted manager to approve now. Otherwise each host waits 24 hours before granting access.")
          showRestore("Check approval")
        case .waitingForHost:
          show("Turn on one of your Atem hosts, then retry.")
          showRestore("Retry")
        case .retryChangedList:
          show("Your account's devices changed. Continue recovery to check again.")
          showRestore("Continue recovery")
        }
      } catch {
        guard valid(id) else { return }
        // Before a verified checkpoint exists, the owner can correct the kit or switch accounts.
        retryKit = nil
        resume()
        label.text = error.localizedDescription
      }
    }
  }

  @objc private func reviewHomeSetup() {
    guard task == nil, valid(generation) else { return }
    let id = generation
    let review = UIAlertController(title: "Start with this phone?",
      message: "Account: " + owner + "\n\nThis phone becomes your account's first manager, and this account will own your hosts. If you use Astation on another device, scan a setup code from it instead.",
      preferredStyle: .alert)
    review.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    review.addAction(UIAlertAction(title: "Continue", style: .default) { [weak self] _ in
      guard let self, valid(id) else { return }
      show("Setting up this phone with Station...")
      task = Task { [weak self] in
        guard let self else { return }
        defer { if generation == id { task = nil; auth = nil } }
        do {
          let kit = try await applicant.prepareHomeManager(name: PhoneDeviceName.current, current: { self.valid(id) }) { approval in
            let context = LAContext()
            self.auth = context
            let reason = switch approval {
            case .setup: "Authorize this phone's manager setup and show its Recovery Kit."
            case .backup: "Back up this account's data key to your Recovery Kit, and record this account as your hosts' owner."
            case .owner: "Record this account as your hosts' owner."
            }
            return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
              localizedReason: reason)) == true
          }
          guard valid(id) else { return }
          show("Save your Recovery Kit to finish setup.")
          presentRecovery(kit.text(), setupKit: kit, id: id)
        } catch {
          guard valid(id) else { return }
          enrollmentChanged?()
          showHomeError(error)
        }
      }
    })
    present(review, animated: true)
  }

  func showSavedKit() {
    guard let genesis = recoveryKitGenesis, valid(generation), task == nil else { return }
    let id = generation
    show("Checking your device list and encrypted backup...")
    task = Task { [weak self] in
      guard let self else { return }
      defer { if generation == id { task = nil; auth = nil } }
      do {
        let confirm = {
          let context = LAContext()
          self.auth = context
          return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Show the \(self.recoveryTitle) for this device list.")) == true
        }
        let text: String
        var shown: (() -> Void)?
        if let kid = encryptionKeyID {
          text = try await applicant.encryptionRecoveryKey(genesis: genesis, kid: kid, current: { self.valid(id) }, confirm: confirm)
          let account = try applicant.localMembership().accountId()
          // Settings' out-of-date note clears once the owner has finished reviewing the current kid's key.
          shown = { [weak self] in
            EncryptionRecoveryShown.record(kid: kid, account: account)
            self?.recoveryKeyShown?()
          }
        } else {
          let kit = try await applicant.exportedRecoveryKit(genesis: genesis, current: { self.valid(id) }, confirm: confirm)
          text = kit.text()
        }
        guard valid(id) else { return }
        presentRecovery(text, id: id, shown: shown)
      } catch { if valid(id) { showHomeError(error) } }
    }
  }

  /// `shown` runs once the owner chose Done.
  private func presentRecovery(_ text: String, setupKit: RemoteRecoveryKit? = nil, id: UUID, shown: (() -> Void)? = nil) {
    let review = PhoneRecoveryKitReview(text: text, title: recoveryTitle, alreadySaved: setupKit == nil, current: { [weak self] in
      guard let self else { return false }
      return valid(id) && presentedViewController is UIHostingController<PhoneRecoveryKitReview>
    }, finish: { [weak self] saved in
      guard let self, valid(id) else { return }
      if saved { shown?() }
      let finished = UUID()
      generation = finished
      dismiss(animated: true) { [weak self] in
        guard let self, valid(finished) else { return }
        guard let kit = setupKit else { close(); return }
        do {
          if saved {
            try applicant.confirmHomeKitSaved(kit)
            enrollmentChanged?()
            close()
          } else {
            resume()
          }
        } catch { showHomeError(error) }
      }
    })
    let screen = UIHostingController(rootView: review)
    screen.isModalInPresentation = true
    present(screen, animated: true)
  }

  private func showHomeError(_ error: Error) {
    resume()
    label.text = error.localizedDescription
  }

  @objc private func performAction() {
    guard task == nil, valid(generation) else { return }
    if let unavailableRequest {
      do {
        try applicant.discardPendingRequest(unavailableRequest)
        enrollmentChanged?()
        resume()
      } catch { label.text = error.localizedDescription }
      return
    }
    if recoveryKitGenesis != nil { showSavedKit(); return }
    if let invitation {
      let id = generation
      task = Task { [weak self] in
        guard let self else { return }
        do {
          _ = try await applicant.apply(invitation, name: PhoneDeviceName.current,
            current: { self.valid(id) }, confirm: {
              let context = LAContext()
              self.auth = context
              return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Confirm this device's request for access to your Agora.Build account.")) == true
            })
          guard valid(id) else { return }
          auth = nil
          self.invitation = nil
          task = nil
          enrollmentChanged?()
          resume()
        } catch {
          guard valid(id) else { return }
          auth = nil
          task = nil
          if error as? RemoteDeviceEnrollmentError == .expired {
            self.invitation = nil
            show(error.localizedDescription, button: "Scan a setup code")
          } else {
            show(error.localizedDescription, button: "Try again")
          }
        }
      }
      return
    }
    do {
      if let request = try applicant.pendingRequest() { try poll(request); return }
    } catch { show(error.localizedDescription); return }
    let id = generation
    let scanner = EnrollmentScanner()
    scanner.onResult = { [weak self, weak scanner] result in
      scanner?.dismiss(animated: true) {
        guard let self, self.valid(id) else { return }
        do {
          let invitation = try self.applicant.invitation(scannedJSON: result.get())
          self.invitation = invitation
          self.show("Account: " + self.owner + "\nStation: " + invitation.station +
            "\nRequested access: " + invitation.roles.joined(separator: ", "), button: "Confirm device request")
        } catch { self.show(error.localizedDescription, button: "Scan a setup code") }
      }
    }
    present(UINavigationController(rootViewController: scanner), animated: true)
  }

  private func poll(_ request: RemoteDeviceEnrollmentRequest) throws {
    guard task == nil else { return }
    let id = generation
    let code = try request.safetyCode
    show("Compare this code with the one on your trusted device.\n\n" + code)
    task = Task { [weak self] in
      guard let self else { return }
      defer { if generation == id { task = nil } }
      do {
        while valid(id) {
          if let device = try await applicant.refresh(current: { self.valid(id) }) {
            guard valid(id) else { return }
            enrollmentChanged?()
            show("Device enrollment saved on this phone. Device ID: " + device.deviceID)
            return
          }
          try await Task.sleep(nanoseconds: 2_000_000_000)
        }
      } catch RemoteDeviceEnrollmentError.expired {
        guard valid(id) else { return }
        show("The setup code expired. Show a new code on your trusted device.", button: "Scan a setup code")
      } catch RemoteDeviceEnrollmentTransportError.closed, RemoteDeviceEnrollmentTransportError.notFound,
              RemoteDeviceEnrollmentTransportError.conflict {
        guard valid(id) else { return }
        show("This setup code is no longer available. If your manager approved this phone, check Devices and Security on the manager.",
          button: "Clear request and return to setup")
        unavailableRequest = request
      } catch {
        guard valid(id) else { return }
        show(error.localizedDescription + "\n\n" + code, button: "Retry")
      }
    }
  }
}

private final class EnrollmentScanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  var onResult: ((Result<String, Error>) -> Void)?
  private let capture = AVCaptureSession()
  private let queue = DispatchQueue(label: "build.agora.astation.enrollment-camera")
  private var preview: AVCaptureVideoPreviewLayer?
  private var visible = false

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Scan setup code"
    navigationItem.largeTitleDisplayMode = .never
    view.backgroundColor = .black
    navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
    let layer = AVCaptureVideoPreviewLayer(session: capture)
    layer.videoGravity = .resizeAspectFill
    view.layer.addSublayer(layer)
    preview = layer
  }
  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
  }
  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    visible = true
    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self, self.visible else { return }
        guard granted, let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
          self.finish(.failure(ScanError.camera)); return
        }
        let output = AVCaptureMetadataOutput()
        self.capture.beginConfiguration()
        guard self.capture.canAddInput(input) else {
          self.capture.commitConfiguration(); self.finish(.failure(ScanError.camera)); return
        }
        self.capture.addInput(input)
        guard self.capture.canAddOutput(output) else {
          self.capture.commitConfiguration(); self.finish(.failure(ScanError.camera)); return
        }
        self.capture.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
          self.capture.commitConfiguration(); self.finish(.failure(ScanError.camera)); return
        }
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        self.capture.commitConfiguration()
        let capture = self.capture
        self.queue.async { capture.startRunning() }
      }
    }
  }
  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    visible = false
    let capture = self.capture
    queue.async { capture.stopRunning() }
  }
  private enum ScanError: LocalizedError {
    case camera
    var errorDescription: String? { "Allow camera access in Settings to scan a setup code." }
  }
  private func finish(_ result: Result<String, Error>) {
    guard visible else { return }
    visible = false
    let callback = onResult
    onResult = nil
    callback?(result)
  }
  @objc private func cancel() { dismiss(animated: true) }
  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                      from connection: AVCaptureConnection) {
    guard let text = metadataObjects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first,
          text.utf8.count <= 65_536 else { return }
    finish(.success(text))
  }
}

/// The kid whose encryption recovery key the owner last opened, per data account. After a rotation the saved key is
/// out of date until it is shown again.
enum EncryptionRecoveryShown {
  private static func name(_ account: String) -> String { RemotePhoneFreshStart.shownRecoveryKidKey + account }
  static func kid(account: String) -> String? { UserDefaults.standard.string(forKey: name(account)) }
  static func record(kid: String, account: String) { UserDefaults.standard.set(kid, forKey: name(account)) }
}
