import AstationRemote
import LocalAuthentication
import UIKit

@MainActor
final class PhoneHostPairingViewController: UIViewController {
  private let applicant: RemotePhoneEnrollment
  private let accountCurrent: () -> Bool
  private let heading = UILabel()
  private let input = UITextField()
  private let message = UILabel()
  private let code = UILabel()
  private let problem = UILabel()
  private let action = UIButton(type: .system)
  private let cancel = UIButton(type: .system)
  private var pairing: RemotePhonePairing?
  private var generation = UUID()
  private var auth: LAContext?
  private var foreground = true
  private var verificationSent = false
  /// The last host paired here, once this phone has approved it.
  private(set) var pairedHost: String?

  init(applicant: RemotePhoneEnrollment, current: @escaping () -> Bool) {
    self.applicant = applicant
    accountCurrent = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    PhonePageStyle.page(self)
    PhonePageStyle.field(input, face: .mono)
    input.placeholder = "ABCD-2345"
    input.accessibilityLabel = "Code from atem pair"
    input.autocorrectionType = .no
    input.autocapitalizationType = .allCharacters
    input.spellCheckingType = .no
    input.keyboardType = .asciiCapable
    input.addTarget(self, action: #selector(codeChanged), for: .editingChanged)
    PhonePageStyle.text(heading)
    heading.font = PhonePageStyle.font(.serif, 27)
    heading.accessibilityTraits = .header
    PhonePageStyle.text(message)
    PhonePageStyle.text(problem)
    problem.textColor = PhonePageStyle.amber
    PhonePageStyle.code(code)
    code.accessibilityLabel = "Safety code"
    PhonePageStyle.primary(action)
    action.addTarget(self, action: #selector(advance), for: .touchUpInside)
    PhonePageStyle.secondary(cancel)
    cancel.setTitle("Cancel", for: .normal)
    cancel.addTarget(self, action: #selector(close), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [heading, message, input, code, problem, action, cancel])
    stack.axis = .vertical
    stack.spacing = 16
    stack.setCustomSpacing(10, after: heading)
    stack.setCustomSpacing(6, after: action)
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
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 30),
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
    heading.text = "Pair host"
    message.attributedText = instructions
    problem.text = error
    problem.isHidden = error == nil
    input.isHidden = false
    code.isHidden = true
    code.text = nil
    action.isHidden = false
    action.setTitle("Continue", for: .normal)
    cancel.isHidden = false
  }

  private var instructions: NSAttributedString {
    let text = NSMutableAttributedString()
    func add(_ words: String, _ face: PhonePageStyle.Face = .sans) {
      text.append(NSAttributedString(string: words, attributes: [
        .font: PhonePageStyle.font(face, face == .mono ? 14 : 15), .foregroundColor: PhonePageStyle.ink
      ]))
    }
    add("Run ")
    add("atem pair", .mono)
    add(" on the machine, then type its code.")
    // Atem uses the released Station by itself.
    guard applicant.station != "https://station.agora.build" else { return text }
    add("\n\nThis app uses another Station, so first run this there:\n")
    add("atem config set astation_relay_url '" + applicant.station + "'", .mono)
    return text
  }

  @objc private func close() { navigationController?.presentingViewController?.dismiss(animated: true) }

  private func valid(_ id: UUID) -> Bool {
    generation == id && foreground && UIApplication.shared.isProtectedDataAvailable && accountCurrent()
      && navigationController?.topViewController === self
  }

  private func reset() {
    generation = UUID()
    verificationSent = false
    auth?.invalidate()
    auth = nil
    pairing?.cancel()
    pairing = nil
    code.text = nil
    input.text = nil
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    navigationController?.setNavigationBarHidden(true, animated: false)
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

  @objc private func codeChanged() {
    let text = input.text ?? ""
    let caret = input.selectedTextRange.map { input.offset(from: input.beginningOfDocument, to: $0.end) } ?? text.utf16.count
    let (formatted, at) = PairingCode.formatted(text, caret: caret)
    guard text != formatted else { return }
    input.text = formatted
    if let position = input.position(from: input.beginningOfDocument, offset: at) {
      input.selectedTextRange = input.textRange(from: position, to: position)
    }
  }

  @objc private func advance() {
    let id = generation
    guard valid(id) else { return }
    if verificationSent { return close() }
    problem.isHidden = true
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
        pairing = try applicant.beginHostPairing(code: input.text ?? "", label: PhoneDeviceName.current,
          current: { [weak self] in self?.valid(id) == true }, observe: { [weak self] state in
            guard let self, valid(id) else { return }
            render(state)
          }, review: { [weak self] request in
            guard let self, valid(id) else { return }
            heading.text = "Pair " + request.name + "?"
            message.text = "Host ID: " + request.host
            action.setTitle("Pair", for: .normal)
            action.isHidden = false
          }, compare: { [weak self] safety in
            guard let self, valid(id) else { return }
            heading.text = "Do the codes match?"
            message.text = "The machine must show the same safety code. Confirm it there too."
            if safety.includesAccountKey { message.text?.append(" Pairing shares your account key with it.") }
            code.text = safety.code
            code.accessibilityValue = safety.code
            code.isHidden = false
            action.setTitle("They match", for: .normal)
            action.isHidden = false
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
    case .preparing, .connecting: message.text = "Connecting…"
    case .waitingForHost, .waitingForVerification: message.text = "Waiting for the machine…"
    case .confirmingPairing: message.text = "Checking the pairing request…"
    case .verifying: message.text = "Waiting for the safety code…"
    case .verified:
      verificationSent = true
      pairedHost = pairing?.request?.host
      heading.text = "Confirm on the machine"
      message.text = "This phone confirmed the code. Confirm it in atem pair too, then tap Done."
      action.setTitle("Done", for: .normal)
      action.isHidden = false
      cancel.isHidden = true
    case .failed(let text):
      auth?.invalidate()
      auth = nil
      entry(text)
    @unknown default: entry("Open pairing again to continue.")
    }
  }
}
