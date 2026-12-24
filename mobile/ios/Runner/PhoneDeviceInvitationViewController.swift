import AstationRemote
import CoreImage
import LocalAuthentication
import UIKit

@MainActor
final class PhoneDeviceInvitationViewController: UIViewController {
  private let manager: RemotePhoneDeviceInvitations
  private let current: () -> Bool
  private let message = UILabel()
  private let code = UILabel()
  private let qr = UIImageView()
  private let roles = UISegmentedControl(items: ["View only", "View and control"])
  private let action = UIButton(type: .system)
  private let cancel = UIButton(type: .system)
  private var step: RemotePhoneDeviceInvitations.Step?
  private var task: Task<Void, Never>?
  private var auth: LAContext?
  private var generation = UUID()

  init(manager: RemotePhoneDeviceInvitations, current: @escaping () -> Bool) {
    self.manager = manager
    self.current = current
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Add a trusted device"
    view.backgroundColor = .systemBackground
    message.numberOfLines = 0
    message.font = .preferredFont(forTextStyle: .body)
    message.adjustsFontForContentSizeCategory = true
    code.font = .monospacedSystemFont(ofSize: 24, weight: .medium)
    code.textAlignment = .center
    qr.contentMode = .scaleAspectFit
    qr.layer.magnificationFilter = .nearest
    qr.backgroundColor = .white
    qr.isAccessibilityElement = true
    qr.accessibilityLabel = "Private device setup QR code"
    roles.selectedSegmentIndex = 0
    roles.accessibilityLabel = "New device permissions"
    action.configuration = .filled()
    action.addTarget(self, action: #selector(advance), for: .touchUpInside)
    cancel.setTitle("Cancel invitation", for: .normal)
    cancel.addTarget(self, action: #selector(closeInvitation), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [message, roles, qr, code, action, cancel])
    stack.axis = .vertical
    stack.spacing = 16
    let scroll = UIScrollView()
    view.addSubview(scroll)
    scroll.addSubview(stack)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -16)
    ])
    let height = qr.heightAnchor.constraint(equalToConstant: 280)
    height.priority = .defaultHigh
    height.isActive = true
    navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
    for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                 UIApplication.protectedDataWillBecomeUnavailableNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(hidePrivateState(_:)), name: name, object: nil)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    resume()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    invalidate()
  }

  private func valid(_ epoch: UUID) -> Bool {
    generation == epoch && current() && !Task.isCancelled && viewIfLoaded?.window != nil &&
      navigationController?.topViewController === self && UIApplication.shared.isProtectedDataAvailable &&
      UIApplication.shared.applicationState != .background
  }

  private func invalidate() {
    generation = UUID()
    task?.cancel()
    task = nil
    auth?.invalidate()
    auth = nil
    clear()
  }

  private func clear() {
    step = nil
    qr.image = nil
    code.text = nil
    message.text = nil
    for item: UIView in [qr, code, roles, action, cancel] { item.isHidden = true }
  }

  @objc private func hidePrivateState(_ notification: Notification) {
    view.isHidden = true
    // LocalAuthentication can temporarily deactivate the scene. Only that prompt may survive inactivity.
    if auth == nil || notification.name != UIApplication.willResignActiveNotification {
      invalidate()
    }
  }

  @objc private func resume() {
    guard valid(generation), UIApplication.shared.applicationState == .active else { return }
    view.isHidden = false
    if task == nil { start() }
  }

  @objc private func done() {
    invalidate()
    dismiss(animated: true)
  }

  @objc private func closeInvitation() { start(cancelExisting: true) }

  @objc private func advance() {
    switch step {
    case .chooseAccess: start(roles: roles.selectedSegmentIndex == 0 ? ["view"] : ["control", "view"])
    case .compare(_, let review): start(approval: review)
    case .expiredPending(let review): start(expiredApproval: review)
    case .approved, .expiredRecorded, .deviceIDAlreadyUsed: start(cancelExisting: true)
    case nil: start()
    case .scan: break
    }
  }

  private func confirm(_ reason: String, current: () -> Bool) async -> Bool {
    guard current(), UIApplication.shared.applicationState == .active else { return false }
    let context = LAContext()
    auth = context
    defer { if auth === context { auth = nil } }
    return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true && current()
  }

  private func start(roles selected: [String]? = nil, approval: RemoteNativeEnrollment? = nil,
                     expiredApproval: RemoteNativeEnrollment? = nil, cancelExisting: Bool = false) {
    let epoch = generation
    guard valid(epoch), UIApplication.shared.applicationState == .active else { return }
    // Polling a displayed code yields between reads so the owner can cancel it.
    let previous = task
    previous?.cancel()
    generation = UUID()
    let id = generation
    clear()
    message.text = approval == nil ? "Checking the invitation..." : "Checking device approval..."
    task = Task { [weak self] in
      guard let self else { return }
      defer { if generation == id { task = nil; auth = nil } }
      await previous?.value
      let active = { [weak self] in self?.valid(id) == true }
      guard active() else { return }
      do {
        if cancelExisting { try await manager.cancel(current: active) }
        if let approval {
          try await manager.approve(approval, current: active) { request in
            let reason = "Approve " + request.deviceName + " with " + request.roles.joined(separator: " and ") + " access?"
            return await confirm(reason, current: active)
          }
        }
        if let expiredApproval {
          try await manager.retryExpiredApproval(expiredApproval, current: active) {
            await confirm("Record the saved approval for " + expiredApproval.deviceID + "?", current: active)
          }
        }
        var nextRoles = selected
        while active() {
          let next = try await manager.read(roles: nextRoles, current: active)
          nextRoles = nil
          guard active() else { return }
          try render(next)
          guard case .scan = next else { return }
          try await Task.sleep(for: .seconds(2))
        }
      } catch {
        guard valid(id) else { return }
        clear()
        message.text = error.localizedDescription
        action.isHidden = false
        action.setTitle("Check again", for: .normal)
        cancel.isHidden = false
      }
    }
  }

  private func render(_ next: RemotePhoneDeviceInvitations.Step) throws {
    if case .scan(let previous) = step, case .scan(let current) = next, previous == current { return }
    clear()
    step = next
    switch next {
    case .chooseAccess:
      message.text = "Choose what the new device can do."
      roles.isHidden = false
      action.isHidden = false
      action.setTitle("Show setup code", for: .normal)
    case .scan(let invitation):
      guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw RemoteDeviceEnrollmentError.invalidMessage }
      filter.setValue(Data(try invitation.qrJSON().utf8), forKey: "inputMessage")
      filter.setValue("M", forKey: "inputCorrectionLevel")
      guard let output = filter.outputImage else { throw RemoteDeviceEnrollmentError.invalidMessage }
      let padded = output.composited(over: CIImage(color: .white).cropped(to: output.extent.insetBy(dx: -4, dy: -4)))
      let image = padded.transformed(by: .init(scaleX: 4, y: 4))
      guard let bitmap = CIContext().createCGImage(image, from: image.extent) else { throw RemoteDeviceEnrollmentError.invalidMessage }
      qr.image = UIImage(cgImage: bitmap)
      qr.isHidden = false
      cancel.isHidden = false
      message.text = "On the other device, sign in to the same Agora.Build account and scan this code in Astation."
    case .compare(let request, _):
      message.text = "Compare the code on " + request.deviceName + ". It will receive " + request.roles.joined(separator: " and ") + " access."
      code.text = try request.safetyCode
      code.isHidden = false
      action.isHidden = false
      action.setTitle("Codes match — approve", for: .normal)
      cancel.isHidden = false
    case .approved:
      message.text = "Access approved. Finish setup on the other device."
      action.isHidden = false
      action.setTitle("Add another device", for: .normal)
    case .deviceIDAlreadyUsed(let device):
      message.text = "Device ID " + device + " was used on this list before. Check its access in Account > Devices and Security."
      action.isHidden = false
      action.setTitle("Close invitation", for: .normal)
    case .expiredPending(let review):
      message.text = "The setup code expired before Station confirmed the approval. Retry to record the signed " +
        review.roles.joined(separator: " and ") + " access for " + review.deviceID +
        ". The other device can no longer receive its setup keys with this code."
      action.isHidden = false
      action.setTitle("Retry signed approval", for: .normal)
    case .expiredRecorded(let device):
      message.text = "Station recorded the device approval for " + device + ". The setup code has expired."
      action.isHidden = false
      action.setTitle("Close invitation", for: .normal)
    }
  }
}
