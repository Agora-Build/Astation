import AstationRemote
import LocalAuthentication
import UIKit

@MainActor
final class PhoneManagerAccessViewController: UIViewController {
  private let applicant: RemotePhoneEnrollment
  private let current: () -> Bool
  private let detail = UILabel()
  private let code = UILabel()
  private let primary = UIButton(type: .system)
  private let cancel = UIButton(type: .system)
  private let again = UIButton(type: .system)
  private var state: RemoteManagerAccessState?
  private var operation: Task<Void, Never>?
  private var authentication: LAContext?
  private var expiryTimer: Timer?
  private var generation = UUID()
  var onActivation: (() -> Void)?

  init(applicant: RemotePhoneEnrollment, current: @escaping () -> Bool) {
    self.applicant = applicant
    self.current = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Manager access"
    view.backgroundColor = .systemBackground
    detail.numberOfLines = 0
    detail.font = .preferredFont(forTextStyle: .body)
    detail.adjustsFontForContentSizeCategory = true
    code.font = .monospacedDigitSystemFont(ofSize: 36, weight: .medium)
    primary.addTarget(self, action: #selector(advance), for: .touchUpInside)
    cancel.setTitle("Cancel request", for: .normal)
    cancel.addTarget(self, action: #selector(cancelRequest), for: .touchUpInside)
    again.setTitle("Request a new code", for: .normal)
    again.addTarget(self, action: #selector(requestAgain), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [detail, code, primary, again, cancel])
    stack.axis = .vertical
    stack.alignment = .leading
    stack.spacing = 18
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24)
    ])
    navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(hide), name: UIApplication.willResignActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(invalidate), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(invalidate), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); resume() }
  override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); invalidate() }
  @objc private func done() { invalidate(); dismiss(animated: true) }
  private var visible: Bool {
    current() && viewIfLoaded?.window != nil && navigationController?.topViewController === self &&
      UIApplication.shared.isProtectedDataAvailable && UIApplication.shared.applicationState != .background
  }
  @objc private func hide() {
    view.isHidden = true
    if authentication == nil { invalidate() }
  }
  @objc private func invalidate() {
    view.isHidden = true
    generation = UUID()
    operation?.cancel(); operation = nil
    authentication?.invalidate(); authentication = nil
    expiryTimer?.invalidate(); expiryTimer = nil
    state = nil; code.text = nil
  }
  @objc private func resume() {
    guard visible, UIApplication.shared.applicationState == .active else { return }
    view.isHidden = false
    if operation == nil { run(.refresh) }
  }
  @objc private func advance() {
    switch state {
    case .available, .expired, .changed, .denied, .cancelled: run(.request)
    default: run(.refresh)
    }
  }
  @objc private func requestAgain() { run(.request) }
  @objc private func cancelRequest() {
    if case .waiting(let id, _, _) = state { run(.cancel(id: id)) }
  }
  private func render(_ value: RemoteManagerAccessState) {
    state = value
    primary.isHidden = false; cancel.isHidden = true; again.isHidden = true
    primary.setTitle("Check status", for: .normal)
    switch value {
    case .available, .expired, .changed:
      switch value {
      case .expired: detail.text = "Your code expired."
      case .changed: detail.text = "The device list changed. Request a new code."
      default: detail.text = "Ask a manager on your account to approve this device."
      }
      primary.setTitle("Request Manager Access", for: .normal)
    case .waiting(_, let digits, let expires):
      let end = Date(timeIntervalSince1970: Double(expires) / 1000)
      guard end.timeIntervalSinceNow > 0 else { runAfterExpiry(); return }
      code.text = digits; cancel.isHidden = false
      detail.text = "Enter this code on your existing manager. It expires at " + end.formatted(date: .omitted, time: .standard) + "."
      expiryTimer = Timer.scheduledTimer(withTimeInterval: end.timeIntervalSinceNow, repeats: false) { [weak self] _ in
        Task { @MainActor in self?.runAfterExpiry() }
      }
    case .approved:
      detail.text = "Your manager approved this phone. Finishing manager setup..."
      primary.isHidden = true
    case .denied: detail.text = "A manager denied this request."; primary.setTitle("Request again", for: .normal)
    case .cancelled: detail.text = "You cancelled this request."; primary.setTitle("Request again", for: .normal)
    }
  }
  private func render(_ activation: RemoteManagerActivation) {
    primary.isHidden = false; cancel.isHidden = true; again.isHidden = true
    primary.setTitle("Check again", for: .normal)
    switch activation {
    case .notManager:
      detail.text = "Your manager approved this phone. Waiting for it to publish manager access. Keep Astation open on that manager. If it can't finish, request a new code."
      again.isHidden = false
    case .waitingForHandoff:
      detail.text = "This phone holds manager access. Waiting for a manager to send the account keys. On a Mac manager, open Settings > Security > Review Manager Requests."
    case .waitingForEncryption:
      detail.text = "This phone is a manager. To pair an Atem, turn on encryption on the Mac that approved this phone. Then open Review Manager Requests on that Mac and check again here."
    case .staleHandoff:
      detail.text = "The account keys or managers changed. On a Mac manager, open Settings > Security > Review Manager Requests, then check again here."
    case .ready:
      detail.text = "This phone is now a manager. You can pair an Atem from Agents."
      primary.isHidden = true
    }
  }
  private func runAfterExpiry() {
    code.text = nil
    cancel.isHidden = true
    render(.expired)
    if operation == nil { run(.refresh) }
  }
  private func run(_ action: RemoteManagerAccessAction) {
    guard operation == nil, visible, UIApplication.shared.applicationState == .active else { return }
    let id = generation
    expiryTimer?.invalidate(); expiryTimer = nil
    state = nil; code.text = nil
    cancel.isHidden = true; primary.isHidden = true; again.isHidden = true
    detail.text = "Checking manager access..."
    operation = Task { [weak self] in
      guard let self else { return }
      let active = { self.visible && self.generation == id && !Task.isCancelled }
      defer { if generation == id { operation = nil; authentication = nil } }
      do {
        let value = try await applicant.managerAccess(action, name: UIDevice.current.name, current: active) {
          guard active() else { return false }
          let auth = LAContext()
          self.authentication = auth
          return (try? await auth.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Request manager access for this device.")) == true && active()
        }
        guard active() else { return }
        render(value)
        guard value == .approved else { return }
        let activation = try await applicant.activateManager(current: active) { _ in
          guard active() else { return false }
          let auth = LAContext()
          self.authentication = auth
          return (try? await auth.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Accept manager access for this device.")) == true && active()
        }
        guard active() else { return }
        render(activation)
        onActivation?()
      } catch {
        guard active() else { return }
        detail.text = error.localizedDescription
        primary.setTitle("Try again", for: .normal); primary.isHidden = false
      }
    }
  }
}
