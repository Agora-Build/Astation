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
  private let newTask = UIButton(type: .system)
  private let savedTasks = UIButton(type: .system)
  private let result = UITextView()
  private var generation = UUID()
  private var active = false
  private var operation: Task<Void, Never>?
  private var timer: Timer?
  private var auth: LAContext?
  private var relay: RemoteRelayClient?
  private var welcomeHead: LogHead?
  private var work: RemoteHostWork?
  private struct SavedTask: Codable {
    let host: RemoteWorkHost
    let session: String
    let id: String
  }
  private var history: RemoteRecoveryStore?
  private var recent: [SavedTask] = []
  private var connectedHost: RemoteWorkHost?

  init(applicant: RemotePhoneEnrollment, current: @escaping () -> Bool) {
    self.applicant = applicant
    accountCurrent = current
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Tasks"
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
    taskID.addTarget(self, action: #selector(taskIDEdited), for: .editingChanged)
    read.setTitle("Read reply", for: .normal)
    read.addTarget(self, action: #selector(readReply), for: .touchUpInside)
    newTask.setTitle("Send a task", for: .normal)
    newTask.showsMenuAsPrimaryAction = true
    savedTasks.setTitle("Recent tasks", for: .normal)
    savedTasks.showsMenuAsPrimaryAction = true
    result.font = .preferredFont(forTextStyle: .body)
    result.adjustsFontForContentSizeCategory = true
    result.isEditable = false
    result.backgroundColor = .clear
    result.accessibilityLabel = "Task reply"
    let stack = UIStackView(arrangedSubviews: [picker, status, newTask, savedTasks, taskID, read, result])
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
    connectedHost = nil
    recent = []
    history = nil
    taskID.text = nil
    newTask.menu = nil
    newTask.isHidden = true
    savedTasks.menu = nil
    savedTasks.isHidden = true
    if let form = presentedViewController as? UIAlertController { form.dismiss(animated: false) }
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
        status.text = "Choose an Atem host."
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
        if history != nil && client.canSubmitDelegatedTask { try requestSessions() }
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
            welcome.atemDeviceId == host.atem_device_id, welcome.hostTrustGen == host.host_trust_gen,
            let device = try? applicant.enrolledDevice(), device.accountID == host.account_id,
            welcome.principal == "member:" + device.deviceID else {
        clearConnection()
        status.text = "The host identity changed. Refresh the signed device list."
        retryPicker()
        return
      }
      welcomeHead = welcome.head
      connectedHost = host
      let control = welcome.permissions.contains("control")
      work.connected(host: host, attachment: welcome.attachmentGen,
        features: control ? Set(welcome.features).intersection(["host.reply", "host.work", "host.delegated"]) : [],
        control: control)
      guard control else { status.text = "This phone needs control access to send tasks and read their replies."; return }
      status.text = work.canReadReply ? "Connected to " + host.atem_device_id : "This Atem does not support reading task replies."
      do {
        let store = try RemoteRecoveryStore(taskHistoryFor: device)
        let data = try store.read()
        recent = try data.map { try PropertyListDecoder().decode([SavedTask].self, from: $0) } ?? []
        history = store
        updateRecent(host)
        if let last = recent.last(where: { $0.host == host }) {
          taskID.text = last.id
          work.selectTaskReceipt(last.id)
        }
        if relay != nil && work.canSubmitDelegatedTask { try requestSessions() }
      } catch {
        status.text = error.localizedDescription
      }
      updateReadButton()
      timer?.invalidate()
      timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor in if let self, self.valid(id) { self.work?.tick() } }
      }
    case .update(.family(let family, let op, let json)) where family == "session" && op == "host_work_result":
      _ = work.receive(json)
    case .update(.error(_, _, _, let json)):
      _ = work.receive(json)
    case .update(.registry):
      updateSessions()
    case .update(.membershipHead(_, let head, _)) where head == welcomeHead:
      break
    case .update(.membershipHead):
      clearConnection()
      status.text = "The signed device list changed. Refresh Atem hosts to reconnect."
      retryPicker()
    case .update(.fenced):
      clearConnection()
      status.text = host.atem_device_id + " ended this phone's access to the connection. Refresh Atem hosts to reconnect."
      retryPicker()
    case .closed(let error):
      let wasConnected = connectedHost != nil
      clearConnection()
      if let refusal = error as? RemoteRelayHandshakeError {
        status.text = "Could not connect to " + host.atem_device_id + ". Station returned HTTP " + String(refusal.statusCode) + "."
      } else if wasConnected {
        status.text = "Disconnected from " + host.atem_device_id + ". Reconnect to check your tasks."
      } else {
        status.text = "Could not establish a secure connection to " + host.atem_device_id + ". Refresh Atem hosts to try again."
      }
      retryPicker()
    default: break
    }
  }

  private func requestSessions() throws {
    guard let relay else { throw RemoteChannelError.notReady }
    try relay.perform(.list)
    updateSessions()
  }

  private func updateSessions() {
    newTask.isHidden = work?.canSubmitDelegatedTask != true || history == nil
    guard !newTask.isHidden else { return }
    let sessions = relay?.sessions.filter { $0.state == "running" } ?? []
    let id = generation
    let choices = sessions.map { session in
      UIAction(title: session.provider + " " + session.sessionId, subtitle: session.cwdLabel) { [weak self] _ in
        guard let self, valid(id) else { return }
        compose(for: session)
      }
    }
    let refresh = UIAction(title: "Refresh sessions") { [weak self] _ in
      guard let self, valid(id) else { return }
      do { try requestSessions() } catch { status.text = error.localizedDescription }
    }
    newTask.menu = UIMenu(children: choices + [refresh])
  }

  private func compose(for session: SessionInfo) {
    guard let host = connectedHost, let work, work.canSubmitDelegatedTask, history != nil else { return }
    let id = generation
    let form = UIAlertController(title: "Send a task", message: host.atem_device_id + " / " + session.sessionId +
      "\nThe task expires in one hour.", preferredStyle: .alert)
    form.addTextField { field in
      field.placeholder = "Approved route"
      field.autocorrectionType = .no
      field.autocapitalizationType = .none
    }
    form.addTextField { field in field.placeholder = "Route revision"; field.keyboardType = .numberPad }
    form.addTextField { $0.placeholder = "Prompt" }
    form.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    form.addAction(UIAlertAction(title: "Send", style: .default) { [weak self, weak form] _ in
      guard let self, valid(id), connectedHost == host, let fields = form?.textFields else { return }
      guard let current = relay?.sessions.first(where: {
        $0.sessionId == session.sessionId && $0.processGen == session.processGen && $0.state == "running"
      }) else { status.text = "The session changed. Reconnect and select it again."; return }
      guard let route = fields[0].text, !route.isEmpty, let revision = UInt64(fields[1].text ?? ""), revision > 0,
            let prompt = fields[2].text, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { status.text = "Enter the approved route, its revision and a prompt."; return }
      let task = work.enqueue(session: current, routeID: route, revision: revision, prompt: prompt) { target, task in
        guard let history = self.history, target == host else { throw RemoteRecoveryError.notCommitted }
        let next = Array((self.recent + [SavedTask(host: host, session: current.sessionId, id: task)]).suffix(128))
        try history.write(PropertyListEncoder().encode(next))
        self.recent = next
      }
      if let task, valid(id) {
        taskID.text = task
        result.text = nil
        updateRecent(host)
        updateReadButton()
      }
      if valid(id) { status.text = work.trackingStatus }
    })
    present(form, animated: true)
  }

  private func updateRecent(_ host: RemoteWorkHost) {
    let tasks = recent.reversed().filter { $0.host == host }
    let id = generation
    savedTasks.isHidden = tasks.isEmpty
    savedTasks.menu = UIMenu(children: tasks.map { task in
      UIAction(title: task.id, subtitle: task.session) { [weak self] _ in
        guard let self, valid(id), connectedHost == host, work?.replyLookup?.state != .reading else { return }
        taskID.text = task.id
        readReply()
      }
    })
  }

  @objc private func taskIDEdited() {
    result.text = nil
    work?.selectTaskReceipt(UUID(uuidString: taskID.text ?? "")?.uuidString.lowercased())
    updateReadButton()
  }

  private func updateReadButton() {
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
    let originalID = uuid.uuidString.lowercased()
    taskID.text = originalID
    work.selectTaskReceipt(originalID)
    work.readReply(taskID: originalID)
  }
  private func render(_ id: UUID) {
    guard valid(id), let work else { return }
    updateReadButton()
    if work.needsReconnect {
      status.text = work.trackingStatus ?? work.status
    } else if let progress = work.work.first(where: { $0.task_id == taskID.text }) {
      status.text = "Task " + progress.state + " - " + progress.detail
    } else if let tracking = work.trackingStatus { status.text = tracking }
    guard let lookup = work.replyLookup, lookup.taskID == taskID.text else { return }
    switch lookup.state {
    case .reading: result.text = "Reading the original reply..."
    case .answered(let reply):
      result.text = reply?.text ?? "No reply has been saved for this task."
    case .failed(let message):
      result.text = message
    }
  }
}
