import AVFoundation
import AstationRemote
import LocalAuthentication
import UIKit

@MainActor
final class PhoneEnrollmentViewController: UIViewController {
  let applicant: RemotePhoneEnrollment
  var isCurrent: Bool { accountCurrent() }
  var enrollmentChanged: (() -> Void)?
  private let owner: String
  private let accountCurrent: () -> Bool
  private let label = UILabel()
  private let action = UIButton(type: .system)
  private let homeSetup = UIButton(type: .system)
  private var invitation: RemoteDeviceEnrollmentInvitation?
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
    title = "Set up this device"
    view.backgroundColor = .systemBackground
    label.font = .preferredFont(forTextStyle: .body)
    label.adjustsFontForContentSizeCategory = true
    label.numberOfLines = 0
    action.addTarget(self, action: #selector(performAction), for: .touchUpInside)
    homeSetup.setTitle("Create a device list on this phone", for: .normal)
    homeSetup.addTarget(self, action: #selector(reviewHomeSetup), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [label, action, homeSetup])
    stack.axis = .vertical
    stack.spacing = 20
    stack.alignment = .leading
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24)
    ])
    navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(background), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    center.addObserver(self, selector: #selector(foreground), name: UIApplication.didBecomeActiveNotification, object: nil)
    resume()
  }

  private func show(_ message: String, button: String? = nil) {
    homeSetup.isHidden = true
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
    if presentedViewController is UIAlertController { dismiss(animated: false) }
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
    do {
      if try applicant.hasEnrollmentCheckpoint() {
        show("Device enrollment is saved on this phone.", button: "Open tasks")
      } else if try applicant.hasHomeSetup() {
        show("Finish saving the Recovery Kit for this phone's device list.")
        homeSetup.setTitle("Continue setup", for: .normal)
        homeSetup.isHidden = false
      } else if let code = try applicant.pendingCode() {
        show("Compare this code with the one in Astation on your Mac.\n\n" + code)
        poll(code: code)
      } else {
        show("Scan an invitation to join an existing device list, or start a new list with this phone as its first manager.",
          button: "Scan invitation")
        homeSetup.setTitle("Create a device list on this phone", for: .normal)
        homeSetup.isHidden = false
      }
    } catch { show(error.localizedDescription) }
  }

  @objc private func reviewHomeSetup() {
    guard task == nil, valid(generation) else { return }
    let id = generation
    let review = UIAlertController(title: "Set up this phone as a manager?",
      message: "Account: " + owner + "\n\nThis creates or resumes a separate device list. To use hosts from an existing list, join that list with an invitation.",
      preferredStyle: .alert)
    review.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    review.addAction(UIAlertAction(title: "Continue", style: .default) { [weak self] _ in
      guard let self, valid(id) else { return }
      show("Setting up this phone with Station...")
      task = Task { [weak self] in
        guard let self else { return }
        defer { if generation == id { task = nil; auth = nil } }
        do {
          let kit = try await applicant.prepareHomeManager(name: UIDevice.current.model, current: { self.valid(id) }) { approval in
            let context = LAContext()
            self.auth = context
            let reason = approval == .backup ? "Back up this account's data key to your Recovery Kit." :
              "Authorize this phone's manager setup and show its Recovery Kit."
            return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
              localizedReason: reason)) == true
          }
          guard valid(id) else { return }
          show("Save your Recovery Kit to finish setup.")
          let export = UIAlertController(title: "Save your Recovery Kit",
            message: "Keep a private copy of the complete kit so you can recover your device list.\n\n" + kit.text(),
            preferredStyle: .alert)
          export.addAction(UIAlertAction(title: "Later", style: .cancel) { [weak self] _ in self?.resume() })
          export.addAction(UIAlertAction(title: "I saved the kit", style: .default) { [weak self] _ in
            guard let self, valid(id) else { return }
            do {
              try applicant.confirmHomeKitSaved(kit)
              enrollmentChanged?()
              resume()
            } catch { showHomeError(error) }
          })
          present(export, animated: true)
        } catch { if valid(id) { showHomeError(error) } }
      }
    })
    present(review, animated: true)
  }

  private func showHomeError(_ error: Error) {
    resume()
    label.text = error.localizedDescription
  }

  @objc private func performAction() {
    guard task == nil, accountCurrent() else { return }
    do {
      if try applicant.hasEnrollmentCheckpoint() {
        let screen = PhoneTaskReplyViewController(applicant: applicant, current: accountCurrent)
        navigationController?.pushViewController(screen, animated: true)
        return
      }
    } catch { show(error.localizedDescription); return }
    if let invitation {
      let id = generation
      task = Task { [weak self] in
        guard let self else { return }
        do {
          let code = try await applicant.apply(invitation, name: UIDevice.current.name,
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
          show("Compare this code with the one in Astation on your Mac.\n\n" + code)
          poll(code: code)
        } catch {
          guard valid(id) else { return }
          auth = nil
          task = nil
          if error as? RemoteDeviceEnrollmentError == .expired {
            self.invitation = nil
            show(error.localizedDescription, button: "Scan invitation")
          } else {
            show(error.localizedDescription, button: "Try again")
          }
        }
      }
      return
    }
    do {
      if let code = try applicant.pendingCode() { poll(code: code); return }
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
        } catch { self.show(error.localizedDescription, button: "Scan invitation") }
      }
    }
    present(UINavigationController(rootViewController: scanner), animated: true)
  }

  private func poll(code: String) {
    guard task == nil else { return }
    let id = generation
    show("Compare this code with the one in Astation on your Mac.\n\n" + code)
    task = Task { [weak self] in
      guard let self else { return }
      defer { if generation == id { task = nil } }
      do {
        while valid(id) {
          if let device = try await applicant.refresh(current: { self.valid(id) }) {
            guard valid(id) else { return }
            enrollmentChanged?()
            show("Device enrollment saved on this phone. Device ID: " + device.deviceID, button: "Open tasks")
            return
          }
          try await Task.sleep(nanoseconds: 2_000_000_000)
        }
      } catch RemoteDeviceEnrollmentError.expired {
        guard valid(id) else { return }
        show("The invitation expired. Open a new invitation on your Mac.", button: "Scan invitation")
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
    title = "Scan Mac invitation"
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
    var errorDescription: String? { "Allow camera access in Settings to scan the invitation from your Mac." }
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
