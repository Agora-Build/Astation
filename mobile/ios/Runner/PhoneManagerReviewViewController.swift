import AstationRemote
import LocalAuthentication
import UIKit

/// Other devices' manager requests on a manager phone. Only an owner-authenticated decision here answers one;
/// Home's cards just open this screen.
@MainActor
final class PhoneManagerReviewViewController: UIViewController, UITextFieldDelegate {
  private let applicant: RemotePhoneEnrollment
  private let current: () -> Bool
  /// The request Home's card was for, selected once it loads.
  private var preferred: String?
  private let message = UILabel()
  private let picker = UIButton(type: .system)
  private let details = UITextView()
  private let code = UITextField()
  private let approve = UIButton(type: .system)
  private let deny = UIButton(type: .system)
  private let again = UIButton(type: .system)
  private var reviews: [RemoteManagerAccessReview] = []
  private var selected: RemoteManagerAccessReview?
  private var seen: Set<String> = []
  private var stale = true
  private var operation: Task<Void, Never>?
  private var authentication: LAContext?
  private var expiryTimer: Timer?
  private var generation = UUID()
  /// A request was answered here, or turned out to be closed: Home's notices check again.
  var onDecision: (() -> Void)?

  init(applicant: RemotePhoneEnrollment, request: String?, current: @escaping () -> Bool) {
    self.applicant = applicant
    self.current = current
    preferred = request
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Manager requests"
    view.backgroundColor = .systemBackground
    message.numberOfLines = 0
    message.font = .preferredFont(forTextStyle: .body)
    message.adjustsFontForContentSizeCategory = true
    picker.showsMenuAsPrimaryAction = true
    picker.contentHorizontalAlignment = .leading
    picker.accessibilityLabel = "Requesting device"
    details.isEditable = false
    details.isScrollEnabled = false
    details.backgroundColor = .secondarySystemBackground
    details.layer.cornerRadius = 8
    details.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
    details.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    details.textContainer.lineBreakMode = .byCharWrapping
    code.placeholder = "Six-digit code from the requesting device"
    code.accessibilityLabel = "Six-digit code"
    code.keyboardType = .numberPad
    code.isSecureTextEntry = true
    code.borderStyle = .roundedRect
    code.delegate = self
    code.addTarget(self, action: #selector(updateButtons), for: .editingChanged)
    approve.configuration = .filled()
    approve.setTitle("Approve", for: .normal)
    approve.addTarget(self, action: #selector(approveRequest), for: .touchUpInside)
    deny.setTitle("Deny", for: .normal)
    deny.tintColor = .systemRed
    deny.addTarget(self, action: #selector(denyRequest), for: .touchUpInside)
    again.setTitle("Check again", for: .normal)
    again.addTarget(self, action: #selector(load), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [message, picker, details, code, approve, deny, again])
    stack.axis = .vertical
    stack.spacing = 16
    for button in [deny, again] { button.contentHorizontalAlignment = .leading }
    let scroll = UIScrollView()
    scroll.keyboardDismissMode = .interactive
    view.addSubview(scroll)
    scroll.addSubview(stack)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -16)
    ])
    navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(hide), name: UIApplication.willResignActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(invalidate), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(invalidate), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
    show("Checking for manager requests...")
  }

  override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); resume() }
  override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); invalidate() }
  @objc private func done() { invalidate(); dismiss(animated: true) }

  private var visible: Bool {
    current() && viewIfLoaded?.window != nil && navigationController?.topViewController === self &&
      UIApplication.shared.isProtectedDataAvailable && UIApplication.shared.applicationState != .background
  }

  /// Seen counts only while the request is on screen in the unlocked, active app.
  private var showing: Bool { visible && UIApplication.shared.applicationState == .active }

  private static var wallMs: UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }

  // The code never outlives the screen being in front; only the owner's own prompt may deactivate it.
  @objc private func hide() {
    view.isHidden = true
    code.text = nil
    if authentication == nil { invalidate() }
  }

  @objc private func invalidate() {
    view.isHidden = true
    generation = UUID()
    operation?.cancel(); operation = nil
    authentication?.invalidate(); authentication = nil
    expiryTimer?.invalidate(); expiryTimer = nil
    reviews = []; selected = nil; seen = []; stale = true
    code.text = nil
  }

  @objc private func resume() {
    guard showing else { return }
    view.isHidden = false
    if operation != nil { return }
    if stale { load() } else if let selected { reportSeen(selected) }
  }

  private func show(_ text: String, again title: String? = nil) {
    expiryTimer?.invalidate(); expiryTimer = nil
    selected = nil
    message.text = text
    details.text = nil
    code.text = nil
    for item: UIView in [details, code, approve, deny] { item.isHidden = true }
    picker.isHidden = reviews.count < 2
    again.isHidden = title == nil
    again.setTitle(title, for: .normal)
    updatePicker()
    updateButtons()
  }

  @objc private func load() {
    guard operation == nil, showing else { return }
    stale = false
    reviews = []
    let id = generation
    show("Checking for manager requests...")
    operation = Task { [weak self] in
      guard let self else { return }
      let active = { self.visible && self.generation == id && !Task.isCancelled }
      defer { if generation == id { operation = nil; updateButtons() } }
      do {
        // A manager left without its account keys, as after a lost reply, gets them now. Retried on the next open.
        _ = try? await applicant.sendMissingManagerHandoffs(current: active)
        guard active() else { return }
        let inbox = try await applicant.managerRequestInbox(current: active)
        guard active() else { return }
        let now = Self.wallMs
        reviews = inbox.requests.filter { now < $0.expires }
        if let first = reviews.first(where: { $0.id == preferred }) ?? reviews.first {
          select(first)
        } else if inbox.recentlyExpired || !inbox.requests.isEmpty {
          show("The request expired. On the requesting device, tap Request Manager Access for a new code. Then tap Check again.",
            again: "Check again")
        } else {
          show("No pending requests. On the other device, open Account > Devices and Security, tap Ask to be a manager, then Request Manager Access. When it shows a code, tap Check again.",
            again: "Check again")
        }
        preferred = nil
      } catch {
        guard active() else { return }
        show(error.localizedDescription, again: "Try again")
      }
    }
  }

  private func updatePicker() {
    picker.setTitle(selected.map { $0.name } ?? "Choose a device", for: .normal)
    // Device names repeat; each entry is one authenticated request, told apart by its device ID.
    picker.menu = UIMenu(children: reviews.map { review in
      UIAction(title: review.name, subtitle: review.target, state: review.id == selected?.id ? .on : .off) { [weak self] _ in
        guard let self, self.operation == nil, self.reviews.contains(review) else { return }
        self.select(review)
      }
    })
  }

  private func select(_ review: RemoteManagerAccessReview) {
    let end = Date(timeIntervalSince1970: Double(review.expires) / 1000)
    guard end.timeIntervalSinceNow > 0 else { expired(review); return }
    show("")
    selected = review
    message.text = "Approve this device only if it shows the code you enter. It expires at " +
      end.formatted(date: .omitted, time: .standard) + "."
    details.text = "\(review.name)\n\nDevice ID\n\(review.target)\n\nSigning key\n\(review.signingKey)\n\nEncryption key\n\(review.encryptionKey)"
    for item: UIView in [details, code, approve, deny] { item.isHidden = false }
    again.isHidden = true
    updatePicker()
    updateButtons()
    let requestID = review.id
    expiryTimer = Timer.scheduledTimer(withTimeInterval: end.timeIntervalSinceNow, repeats: false) { [weak self] _ in
      Task { @MainActor in
        guard let self, let selected = self.selected, selected.id == requestID, self.operation == nil else { return }
        self.expired(selected)
      }
    }
    reportSeen(review)
  }

  private func expired(_ review: RemoteManagerAccessReview) {
    let now = Self.wallMs
    reviews.removeAll { $0.id == review.id || $0.expires <= now }
    show(reviews.isEmpty
      ? "The request from \(review.name) expired. On that device, tap Request Manager Access for a new code. Then tap Check again."
      : "The request from \(review.name) expired. Choose another device, or ask for a new code on that device and tap Check again.",
      again: "Check again")
    picker.isHidden = reviews.isEmpty
  }

  private func reportSeen(_ review: RemoteManagerAccessReview) {
    guard showing, !seen.contains(review.id) else { return }
    seen.insert(review.id)
    let id = generation
    Task { [weak self] in
      guard let self else { return }
      let active = { self.generation == id && self.selected?.id == review.id && self.showing }
      // Not shown as an error: the owner still sees the request, and showing it again retries.
      do { try await applicant.reportManagerRequestSeen(review, current: active) }
      catch { if generation == id { seen.remove(review.id) } }
    }
  }

  private var enteredCode: String? {
    guard let text = code.text, text.utf8.count == 6, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return text
  }

  @objc private func updateButtons() {
    let open = selected.map { Self.wallMs < $0.expires } == true && operation == nil && showing
    code.isEnabled = open
    deny.isEnabled = open
    approve.isEnabled = open && enteredCode != nil
    picker.isEnabled = operation == nil
    again.isEnabled = operation == nil
  }

  func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
    let text = ((textField.text ?? "") as NSString).replacingCharacters(in: range, with: string)
    return text.utf8.count <= 6 && text.utf8.allSatisfy { (48...57).contains($0) }
  }

  @objc private func approveRequest() {
    guard let entered = enteredCode else { return }
    decide(code: entered)
  }
  @objc private func denyRequest() { decide(code: nil) }

  private func decide(code entered: String?) {
    guard operation == nil, showing, let review = selected else { return }
    guard Self.wallMs < review.expires else { expired(review); return }
    let id = generation
    code.text = nil
    code.resignFirstResponder()
    message.text = entered == nil ? "Denying manager access..." : "Approving manager access..."
    operation = Task { [weak self] in
      guard let self else { return }
      let active = { self.visible && self.generation == id && !Task.isCancelled }
      // A second prompt only when the role entry is signed too long after the decision's. Finishing an approval
      // already recorded asks once, as an approval.
      var prompts = 0
      defer { if generation == id { operation = nil; authentication = nil; updateButtons() } }
      do {
        let result = try await applicant.decideManagerRequest(review, code: entered, current: active) {
          guard active() else { return false }
          prompts += 1
          let auth = LAContext()
          self.authentication = auth
          defer { if self.authentication === auth { self.authentication = nil } }
          let action = entered == nil ? "Deny" : prompts == 1 ? "Approve" : "Publish"
          return (try? await auth.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "\(action) manager access for \(review.name) (\(review.target)).")) == true && active()
        }
        guard active() else { return }
        reviews = []
        // Approved comes back only once the device's manager role is on the list.
        switch result {
        case .approved where entered == nil:
          show("\(review.name) is already a manager of this account, so it wasn't denied.", again: "Check for other requests")
        case .approved:
          show("Manager added. On \(review.name), open Account > Devices and Security and tap Finish Manager Setup.", again: "Check for other requests")
        case .denied: show("Request denied. \(review.name) can request access again from Account.", again: "Check for other requests")
        case .cancelled: show("\(review.name) cancelled its request.", again: "Check for other requests")
        default: show("Check the request's status. Tap Check again for current requests.", again: "Check again")
        }
        onDecision?()
      } catch {
        guard active() else { return }
        if error as? RemoteDeviceEnrollmentTransportError == .closed {
          expired(review)
          onDecision?()
        } else if error is RemoteManagerReviewError {
          reviews = []
          show(error.localizedDescription, again: "Check again")
          onDecision?()
        } else if Self.wallMs >= review.expires {
          reviews = []
          show("The code has expired. Tap Check again for current requests. The requesting device can check whether its request was approved.",
            again: "Check again")
        } else if error as? RemoteDeviceEnrollmentError == .invalidProof {
          message.text = "That code doesn't match \(review.name). Check the code on that device and enter it again. Nothing was approved."
        } else {
          message.text = error.localizedDescription
        }
      }
    }
    updateButtons()
  }
}
