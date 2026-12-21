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
  private let accept = UIButton(type: .system)
  private let decline = UIButton(type: .system)
  private var state: RemoteManagerAccessState?
  private var offer: RemoteManagerOfferState?
  private var operation: Task<Void, Never>?
  private var authentication: LAContext?
  private var expiryTimer: Timer?
  private var pollTimer: Timer?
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
    accept.setTitle("Accept", for: .normal)
    accept.addTarget(self, action: #selector(acceptOffer), for: .touchUpInside)
    decline.setTitle("Decline", for: .normal)
    decline.addTarget(self, action: #selector(declineOffer), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [detail, code, primary, accept, decline, again, cancel])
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
    pollTimer?.invalidate(); pollTimer = nil
    state = nil; offer = nil; code.text = nil
  }
  @objc private func resume() {
    guard visible, UIApplication.shared.applicationState == .active else { return }
    view.isHidden = false
    if operation == nil { run(.refresh) }
  }
  @objc private func advance() {
    if offer != nil { return run(.refresh) }
    switch state {
    case .available, .expired, .changed, .denied, .cancelled: run(.request)
    default: run(.refresh)
    }
  }
  @objc private func requestAgain() { run(.request) }
  @objc private func cancelRequest() {
    if case .waiting(let id, _, _) = state { run(.cancel(id: id)) }
  }
  @objc private func acceptOffer() {
    if case .open(let id, _, _, _) = offer { answer(.accept(id: id)) }
  }
  @objc private func declineOffer() {
    if case .open(let id, _, _, _) = offer { answer(.decline(id: id)) }
  }
  /// Restored from the Recovery Kit: no manager approved it, and its Kit opens the account keys.
  private var restored: Bool { (try? applicant.isRestoredManager()) == true }
  private func render(_ value: RemoteManagerAccessState) {
    state = value; offer = nil
    primary.isHidden = false; cancel.isHidden = true; again.isHidden = true; accept.isHidden = true; decline.isHidden = true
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
      detail.text = restored ? "This phone was restored from your Recovery Kit. Finishing manager setup..." :
        "Your manager approved this phone. Finishing manager setup..."
      primary.isHidden = true
    case .denied: detail.text = "A manager denied this request."; primary.setTitle("Request again", for: .normal)
    case .cancelled: detail.text = "You cancelled this request."; primary.setTitle("Request again", for: .normal)
    }
  }
  private func render(_ value: RemoteManagerOfferState) {
    state = nil; offer = value
    primary.isHidden = false; cancel.isHidden = true; again.isHidden = true; accept.isHidden = true; decline.isHidden = true
    primary.setTitle("Check again", for: .normal)
    switch value {
    case .none: render(RemoteManagerAccessState.available)
    case .open(_, _, let name, let expires):
      let end = Date(timeIntervalSince1970: Double(expires) / 1000)
      guard end.timeIntervalSinceNow > 0 else { return render(RemoteManagerOfferState.expired) }
      detail.text = "\(name) offers to make this phone a manager of your account. It expires at " +
        end.formatted(date: .omitted, time: .standard) + "."
      primary.isHidden = true; accept.isHidden = false; decline.isHidden = false
      expiryTimer = Timer.scheduledTimer(withTimeInterval: end.timeIntervalSinceNow, repeats: false) { [weak self] _ in
        Task { @MainActor in
          guard let self, self.operation == nil, case .open = self.offer else { return }
          self.render(RemoteManagerOfferState.expired)
        }
      }
    case .accepted(let name):
      detail.text = "Accepted. Waiting for \(name) to finish. Keep Astation open there."
      primary.isHidden = true
      pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
        Task { @MainActor in self?.run(.refresh) }
      }
    case .declined: detail.text = "You declined the offer."
    case .withdrawn: detail.text = "The offer was withdrawn."
    case .expired: detail.text = "The offer expired. Ask for a new one."
    case .changed: detail.text = "The device list changed. Ask for a new offer."
    }
  }
  private func render(_ activation: RemoteManagerActivation) {
    primary.isHidden = false; cancel.isHidden = true; again.isHidden = true; accept.isHidden = true; decline.isHidden = true
    primary.setTitle("Check again", for: .normal)
    switch activation {
    case .notManager:
      detail.text = "Your manager approved this phone. Waiting for it to publish manager access. Keep Astation open on that manager. If it can't finish, request a new code."
      again.isHidden = false
    case .waitingForHandoff where restored:
      detail.text = "This phone was restored from your Recovery Kit. Tap Check again to finish manager setup."
    case .waitingForHandoff:
      detail.text = "This phone holds manager access. Waiting for a manager to send the account keys. On another manager, open Review Manager Requests."
    case .waitingForEncryption where restored:
      detail.text = "This phone was restored from your Recovery Kit. To pair an Atem, it needs your account's encryption setting from another manager. Open Astation on another manager, then check again here."
    case .waitingForEncryption:
      detail.text = "This phone is a manager. To pair an Atem, turn on encryption on the manager that approved this phone. Then open Review Manager Requests there and check again here."
    case .staleHandoff where restored:
      detail.text = "The account keys changed. Check again here."
    case .staleHandoff:
      detail.text = "The account keys changed. On another manager, open Review Manager Requests, then check again here."
    case .ready:
      detail.text = "This phone is now a manager. You can pair an Atem from Agents."
      primary.isHidden = true
    }
  }
  private func runAfterExpiry() {
    code.text = nil
    cancel.isHidden = true
    render(RemoteManagerAccessState.expired)
    if operation == nil { run(.refresh) }
  }
  /// Clears the screen for a new step and returns its generation, or nil when it can't start now.
  private func start() -> UUID? {
    guard operation == nil, visible, UIApplication.shared.applicationState == .active else { return nil }
    expiryTimer?.invalidate(); expiryTimer = nil
    pollTimer?.invalidate(); pollTimer = nil
    state = nil; offer = nil; code.text = nil
    cancel.isHidden = true; primary.isHidden = true; again.isHidden = true; accept.isHidden = true; decline.isHidden = true
    detail.text = "Checking manager access..."
    return generation
  }
  private func answer(_ action: RemoteManagerOfferAction) {
    guard let id = start() else { return }
    operation = Task { [weak self] in
      guard let self else { return }
      let active = { self.visible && self.generation == id && !Task.isCancelled }
      defer { if generation == id { operation = nil; authentication = nil } }
      do {
        let value = try await applicant.managerOffer(action, current: active) { name in
          guard active() else { return false }
          let auth = LAContext()
          self.authentication = auth
          return (try? await auth.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Accept manager access offered by \(name).")) == true && active()
        }
        guard active() else { return }
        render(value)
      } catch {
        guard active() else { return }
        detail.text = error.localizedDescription
        offer = RemoteManagerOfferState.none
        primary.setTitle("Check again", for: .normal); primary.isHidden = false
      }
    }
  }
  private func run(_ action: RemoteManagerAccessAction) {
    guard let id = start() else { return }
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
        switch value {
        case .waiting, .approved: break
        default:
          // No request of its own is open, so a manager may have offered access instead.
          let offered = try await applicant.managerOffer(.refresh, current: active) { _ in false }
          guard active() else { return }
          if offered != .none { return render(offered) }
        }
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
