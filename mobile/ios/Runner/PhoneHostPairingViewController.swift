import AstationRemote
import LocalAuthentication
import UIKit

@MainActor
final class PhoneHostPairingViewController: UIViewController {
  private let applicant: RemotePhoneEnrollment
  private let accountCurrent: () -> Bool
  private let input = UITextField()
  private let message = UILabel()
  private let code = UILabel()
  private let action = UIButton(type: .system)
  private var pairing: RemotePhonePairing?
  private var generation = UUID()
  private var auth: LAContext?
  private var foreground = true
  private var verificationSent = false
  private var storageStatus: RemotePhonePairing.StorageStatus?

  init(applicant: RemotePhoneEnrollment, current: @escaping () -> Bool) {
    self.applicant = applicant
    accountCurrent = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Pair an Atem"
    view.backgroundColor = .systemBackground
    input.placeholder = "ABCD-2345"
    input.accessibilityLabel = "Atem pairing code"
    input.borderStyle = .roundedRect
    input.autocorrectionType = .no
    input.autocapitalizationType = .allCharacters
    input.spellCheckingType = .no
    input.keyboardType = .asciiCapable
    message.numberOfLines = 0
    message.font = .preferredFont(forTextStyle: .body)
    message.adjustsFontForContentSizeCategory = true
    code.font = .monospacedSystemFont(ofSize: 26, weight: .semibold)
    code.adjustsFontSizeToFitWidth = true
    code.accessibilityLabel = "Safety code"
    action.configuration = .filled()
    action.addTarget(self, action: #selector(advance), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [message, input, code, action])
    stack.axis = .vertical
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(scroll)
    scroll.addSubview(stack)
    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
    ])
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(background), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(activate), name: UIApplication.didBecomeActiveNotification, object: nil)
    entry()
  }

  private func entry(_ error: String? = nil) {
    verificationSent = false
    storageStatus = nil
    let station = applicant.station.replacingOccurrences(of: "'", with: "'\\''")
    let instructions = """
      If Atem uses a different Station, set it on the host first.

      atem config set astation_relay_url '\(station)'

      Run atem pair on the host and enter its pairing code here.
      """
    message.text = error.map { $0 + "\n\n" + instructions } ?? instructions
    input.isHidden = false
    code.isHidden = true
    code.text = nil
    action.isHidden = false
    action.setTitle("Connect", for: .normal)
  }

  private func valid(_ id: UUID) -> Bool {
    generation == id && foreground && UIApplication.shared.isProtectedDataAvailable && accountCurrent()
      && navigationController?.topViewController === self
  }

  private func reset() {
    generation = UUID()
    verificationSent = false
    storageStatus = nil
    auth?.invalidate()
    auth = nil
    pairing?.cancel()
    pairing = nil
    code.text = nil
    input.text = nil
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    reset()
  }

  @objc private func background() {
    foreground = false
    view.isHidden = true
    reset()
  }

  @objc private func activate() {
    guard !foreground, UIApplication.shared.isProtectedDataAvailable else { return }
    foreground = true
    view.isHidden = false
    entry()
  }

  @objc private func advance() {
    let id = generation
    guard valid(id) else { return }
    if verificationSent {
      if navigationController?.viewControllers.dropLast().last is PhoneTaskReplyViewController {
        navigationController?.popViewController(animated: true)
      } else {
        navigationController?.presentingViewController?.dismiss(animated: true)
      }
      return
    }
    if let pairing, let safety = pairing.safety {
      action.isHidden = true
      pairing.confirm(safety) { [weak self] in
        guard let self, valid(id) else { return false }
        let context = LAContext()
        auth = context
        defer { if auth === context { auth = nil } }
        let accepted = (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
          localizedReason: "Verify " + safety.host + " and add its key to your device list.")) == true
        return accepted && valid(id)
      }
    } else if let pairing, let request = pairing.request {
      action.isHidden = true
      Task {
        do { try await pairing.allow(request) }
        catch { if valid(id) { reset(); entry(error.localizedDescription) } }
      }
    } else {
      input.resignFirstResponder()
      do {
        pairing = try applicant.beginHostPairing(code: input.text ?? "", label: UIDevice.current.model,
          current: { [weak self] in self?.valid(id) == true }, observe: { [weak self] state in
            guard let self, valid(id) else { return }
            render(state)
          }, review: { [weak self] request in
            guard let self, valid(id) else { return }
            message.text = (request.name == request.host ? "A host wants to pair." : request.name + " wants to pair.") + "\n\nHost ID: " + request.host
            action.setTitle("Allow pairing", for: .normal)
            action.isHidden = false
          }, compare: { [weak self] safety in
            guard let self, valid(id) else { return }
            message.text = "Compare this code with the one displayed by " + safety.host + ". Confirm on both devices if they match."
            message.text?.append(safety.includesAccountKey ? " Approving shares the account data key with this host."
              : " This pairing uses the account’s encryption-off setting.")
            code.text = safety.code
            code.accessibilityValue = safety.code
            code.isHidden = false
            action.setTitle("Codes match", for: .normal)
            action.isHidden = false
          }, storageChanged: { [weak self] state in
            guard let self, valid(id) else { return }
            if case .disconnected = state, case .confirmed? = storageStatus { return }
            storageStatus = state
            if verificationSent { renderStorage() }
          }, confirmUnlock: { [weak self] review in
            guard let self, valid(id) else { return false }
            let context = LAContext()
            auth = context
            defer { if auth === context { auth = nil } }
            return await withTaskCancellationHandler {
              let accepted = (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Allow " + review.host + " to unlock its Atem credentials?")) == true
              return accepted && self.valid(id) && !Task.isCancelled
            } onCancel: { context.invalidate() }
          })
      } catch { entry(error.localizedDescription) }
    }
  }

  private func render(_ state: NativePairingState) {
    input.isHidden = true
    action.isHidden = true
    code.isHidden = true
    switch state {
    case .idle, .cancelled: entry()
    case .preparing, .connecting: message.text = "Connecting to Station..."
    case .waitingForHost, .waitingForVerification: message.text = "Waiting for Atem..."
    case .confirmingPairing: message.text = "Checking the pairing request..."
    case .verifying: message.text = "Waiting for Atem's safety code..."
    case .verified:
      verificationSent = true
      renderStorage()
    case .failed(let text):
      auth?.invalidate()
      auth = nil
      entry(text)
    @unknown default: entry("Open pairing again to continue.")
    }
  }

  private func renderStorage() {
    action.isHidden = true
    switch storageStatus {
    case nil: message.text = "Verification sent. Finish confirmation in Atem and keep this screen open while Atem sets up its storage key."
    case .saved: message.text = "Storage key saved on this phone. Waiting for Atem to confirm."
    case .confirmed:
      message.text = "Pairing complete. Atem confirmed that this phone holds its storage key."
      action.setTitle("Done", for: .normal)
      action.isHidden = false
    case .abandoned: message.text = "Atem cancelled its pending storage key."
    case .disconnected:
      message.text = "The connection closed. Open Account → Paired hosts and choose Storage key status from the host’s menu."
      action.setTitle("Close", for: .normal)
      action.isHidden = false
    case .refused(let reason): message.text = "Could not save Atem's storage key. " + reason
    }
  }
}
