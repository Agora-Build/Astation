import AstationRemote
import AtemClient
import LocalAuthentication
import UIKit

@MainActor
final class PhoneTaskReplyViewController: UIViewController {
  private let applicant: RemotePhoneEnrollment
  private let accountCurrent: () -> Bool
  private let picker = UIButton(type: .system)
  private let status = UILabel()
  private let taskID = UITextField()
  private let read = UIButton(type: .system)
  private let result = UITextView()
  private var generation = UUID()
  private var active = false
  private var operation: Task<Void, Never>?
  private var timer: Timer?
  private var auth: LAContext?
  private var relay: RemoteRelayClient?
  private var welcomeHead: LogHead?
  private var work: RemoteHostWork?

  init(applicant: RemotePhoneEnrollment, current: @escaping () -> Bool) {
    self.applicant = applicant
    accountCurrent = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Task replies"
    view.backgroundColor = .systemBackground
    picker.contentHorizontalAlignment = .leading
    picker.addTarget(self, action: #selector(loadHosts), for: .touchUpInside)
    status.numberOfLines = 0
    status.font = .preferredFont(forTextStyle: .body)
    status.adjustsFontForContentSizeCategory = true
    taskID.borderStyle = .roundedRect
    taskID.placeholder = "Original task ID"
    taskID.accessibilityLabel = "Original task ID"
    taskID.autocapitalizationType = .none
    taskID.autocorrectionType = .no
    taskID.addTarget(self, action: #selector(updateReadButton), for: .editingChanged)
    read.setTitle("Read reply", for: .normal)
    read.addTarget(self, action: #selector(readReply), for: .touchUpInside)
    result.font = .preferredFont(forTextStyle: .body)
    result.adjustsFontForContentSizeCategory = true
    result.isEditable = false
    result.backgroundColor = .clear
    result.accessibilityLabel = "Task reply"
    let stack = UIStackView(arrangedSubviews: [picker, status, taskID, read, result])
    stack.axis = .vertical
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
      stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
    ])
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(background), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(foreground), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    foreground()
  }
  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    background()
  }
  @objc private func foreground() {
    guard !active, viewIfLoaded?.window != nil, navigationController?.topViewController === self,
          accountCurrent(), UIApplication.shared.isProtectedDataAvailable else { return }
    active = true
    view.isHidden = false
    loadHosts()
  }
  @objc private func background() {
    active = false
    clearConnection()
    status.text = nil
    picker.menu = nil
    view.isHidden = true
  }

  private func clearConnection() {
    generation = UUID()
    operation?.cancel()
    operation = nil
    auth?.invalidate()
    auth = nil
    timer?.invalidate()
    timer = nil
    relay?.disconnect()
    relay = nil
    work = nil
    welcomeHead = nil
    result.text = nil
    read.isEnabled = false
  }
  private func valid(_ id: UUID) -> Bool {
    active && generation == id && accountCurrent() && UIApplication.shared.isProtectedDataAvailable
  }
  private func retryPicker() {
    picker.menu = nil
    picker.showsMenuAsPrimaryAction = false
    picker.setTitle("Refresh Atem hosts", for: .normal)
    picker.isEnabled = true
  }
  @objc private func loadHosts() {
    clearConnection()
    retryPicker()
    picker.isEnabled = false
    status.text = "Checking the signed device list..."
    let id = generation
    operation = Task { [weak self] in
      guard let self else { return }
      do {
        let hosts = try await applicant.enrolledHosts { self.valid(id) }
        guard valid(id) else { return }
        picker.isEnabled = true
        guard !hosts.isEmpty else { status.text = "No Atem hosts are enrolled on this account."; return }
        status.text = "Choose the Atem that owns the task."
        picker.setTitle("Choose Atem", for: .normal)
        picker.menu = UIMenu(children: hosts.map { host in
          UIAction(title: host.atem_device_id) { [weak self] _ in self?.connect(host) }
        })
        picker.showsMenuAsPrimaryAction = true
      } catch {
        guard valid(id) else { return }
        status.text = error.localizedDescription
        retryPicker()
      }
    }
  }

  private func connect(_ host: RemoteWorkHost) {
    clearConnection()
    let id = generation
    guard valid(id) else { return }
    taskID.text = nil
    picker.setTitle(host.atem_device_id, for: .normal)
    status.text = "Connecting securely..."
    let client = RemoteHostWork(load: { [] }, save: { _ in throw RemoteRecoveryError.notCommitted }, send: { [weak self] json in
      guard let self, valid(id), let relay else { return false }
      return (try? relay.perform(.message(json))) != nil
    })
    work = client
    client.onChange = { [weak self] in self?.render(id) }
    operation = Task { [weak self] in
      guard let self else { return }
      do {
        let link = try await applicant.connect(to: host, current: { self.valid(id) }, confirm: {
          let context = LAContext()
          self.auth = context
          defer { if self.auth === context { self.auth = nil } }
          return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: "Connect this phone to " + host.atem_device_id + ".")) == true
        }, observe: { [weak self] event in self?.handle(event, host: host, generation: id) })
        guard valid(id) else { link.disconnect(); return }
        relay = link
      } catch {
        guard valid(id) else { return }
        clearConnection()
        status.text = error.localizedDescription
        retryPicker()
      }
    }
  }

  private func handle(_ event: RemoteAgentChannel.Event, host: RemoteWorkHost, generation id: UUID) {
    guard valid(id), let work else { return }
    switch event {
    case .ready(let welcome):
      guard welcome.clientKind == "native", welcome.accountId == host.account_id,
            welcome.atemDeviceId == host.atem_device_id, welcome.hostTrustGen == host.host_trust_gen else {
        clearConnection()
        status.text = "The host identity changed. Refresh the signed device list."
        retryPicker()
        return
      }
      welcomeHead = welcome.head
      // This screen can only read saved replies. Launch and outcome controls belong to their own screens.
      work.connected(host: host, attachment: welcome.attachmentGen,
        features: Set(welcome.features).intersection(["host.reply"]), control: false)
      status.text = work.canReadReply ? "Connected to " + host.atem_device_id : "This Atem does not support reading task replies."
      updateReadButton()
      timer?.invalidate()
      timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor in if let self, self.valid(id) { self.work?.tick() } }
      }
    case .update(.family(let family, let op, let json)) where family == "session" && op == "host_work_result":
      _ = work.receive(json)
    case .update(.error(_, _, _, let json)):
      _ = work.receive(json)
    case .update(.membershipHead(_, let head, _)) where head == welcomeHead:
      break
    case .update(.membershipHead), .update(.fenced), .closed:
      clearConnection()
      status.text = "Session closed. Reconnect to read the original reply."
      retryPicker()
    default: break
    }
  }

  @objc private func updateReadButton() {
    let id = taskID.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let pending = work?.replyLookup?.state == .reading
    taskID.isEnabled = !pending
    read.isEnabled = active && !pending && work?.canReadReply == true && UUID(uuidString: id) != nil
  }
  @objc private func readReply() {
    guard valid(generation), let work, work.canReadReply, let text = taskID.text,
          let uuid = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
    taskID.resignFirstResponder()
    result.text = nil
    work.readReply(taskID: uuid.uuidString.lowercased())
  }
  private func render(_ id: UUID) {
    guard valid(id), let work else { return }
    updateReadButton()
    guard let lookup = work.replyLookup else { return }
    switch lookup.state {
    case .reading: status.text = "Reading the original reply..."
    case .answered(let reply):
      status.text = reply == nil ? "No reply has been saved for this task." : "Reply for " + lookup.taskID
      result.text = reply?.text
    case .failed(let message):
      status.text = message
      result.text = nil
    }
  }
}
