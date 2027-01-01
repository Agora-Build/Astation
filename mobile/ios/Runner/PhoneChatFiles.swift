import AstationRemote
import AVFoundation
import Flutter
import ImageIO
import PhotosUI
import QuickLook
import UIKit
import UniformTypeIdentifiers

/// Lets the owner pick files for a message in the system's own windows, which give only what was picked there and need
/// no permission, and copies them into this app's cache.
@MainActor
final class PhoneChatFilePicker: NSObject {
  private typealias Copies = PhoneChatFileCopies
  /// Brings one picked file into `Copies.folder`, off the main thread.
  private typealias Bring = @Sendable () async throws -> (copy: URL, name: String)
  private var answer: CheckedContinuation<[Bring], Never>?
  private(set) var picking = false

  /// The files, and why others can't be sent. Empty when nothing was picked.
  func pick(_ source: String, from presenter: UIViewController) async throws -> [Result<ChatFileDraft, Error>] {
    guard !picking else { throw PhoneAgentRequestError.refused("Finish adding the other files first.") }
    picking = true
    defer { picking = false }
    let found: [Bring]
    switch source {
    case "photos":
      var choice = PHPickerConfiguration()
      choice.filter = .any(of: [.images, .videos])
      choice.selectionLimit = ChatFileDraft.maximumFiles
      choice.selection = .ordered
      choice.preferredAssetRepresentationMode = .compatible
      let picker = PHPickerViewController(configuration: choice)
      picker.delegate = self
      found = await show(picker, from: presenter)
    case "camera":
      guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
        throw PhoneAgentRequestError.refused("This device has no camera.")
      }
      guard await AVCaptureDevice.requestAccess(for: .video) else {
        throw PhoneAgentRequestError.refused("Allow camera access in Settings to take a photo.")
      }
      let picker = UIImagePickerController()
      picker.sourceType = .camera
      picker.mediaTypes = [UTType.image.identifier]
      picker.cameraFlashMode = .off
      picker.delegate = self
      found = await show(picker, from: presenter)
    case "files":
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
      picker.allowsMultipleSelection = true
      picker.delegate = self
      found = await show(picker, from: presenter)
    case "paste": found = UIPasteboard.general.itemProviders.compactMap(Self.copied)
    default: throw PhoneAgentRequestError.refused("These files can’t be added.")
    }
    return await Self.read(found)
  }

  /// Something this app made itself, such as a drawing.
  func add(_ bytes: Data, name: String) async -> Result<ChatFileDraft, Error> {
    await Self.read([{ (try Copies.write(bytes, name: name), name) }])[0]
  }

  /// Looks only at the kinds of what was copied: iOS asks the owner before an app reads it.
  var canPaste: Bool {
    let types = UIPasteboard.general.types(forItemSet: nil) ?? []
    return types.contains { Copies.pasted($0) != nil }
  }

  private func show(_ picker: UIViewController, from presenter: UIViewController) async -> [Bring] {
    await withCheckedContinuation { answer in
      self.answer = answer
      // Not every picker tells its own delegate that it was swiped away.
      picker.presentationController?.delegate = self
      presenter.present(picker, animated: true)
    }
  }

  private func finish(_ found: [Bring]) {
    answer?.resume(returning: found)
    answer = nil
  }

  nonisolated private static func read(_ found: [Bring]) async -> [Result<ChatFileDraft, Error>] {
    var read: [Result<ChatFileDraft, Error>] = []
    for bring in found.prefix(ChatFileDraft.maximumFiles) {
      do {
        let (copy, name) = try await bring()
        let file = try Copies.draft(copy, name: name)
        ChatPictures.keep(file)
        read.append(.success(file))
      } catch { read.append(.failure(error)) }
    }
    if found.count > read.count {
      read.append(.failure(PhoneAgentRequestError.refused("A message can have up to \(ChatFileDraft.maximumFiles) files.")))
    }
    return read
  }

  nonisolated private static func photo(_ provider: NSItemProvider) -> Bring? {
    guard let type = Copies.photo(provider.registeredTypeIdentifiers) else { return nil }
    return { try await bring(provider, type, named: "Photo") }
  }

  nonisolated private static func copied(_ provider: NSItemProvider) -> Bring? {
    guard let type = Copies.pasted(provider.registeredTypeIdentifiers) else { return nil }
    return { try await bring(provider, type, named: type.conforms(to: .image) ? "Picture" : "File") }
  }

  nonisolated private static func bring(_ provider: NSItemProvider, _ type: UTType, named kind: String) async throws -> (copy: URL, name: String) {
    let suggested = provider.suggestedName
    return try await withCheckedThrowingContinuation { done in
      _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        let name = Copies.name(suggested ?? "\(kind) \(Copies.time())", type: type, file: url)
        // The file is gone when this returns.
        done.resume(with: Result {
          guard let url else { throw ChatFileDraft.Refusal.unreadable(name) }
          return (try Copies.take(url, name: name, moving: false), name)
        })
      }
    }
  }
}

extension PhoneChatFilePicker: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    finish(results.compactMap { Self.photo($0.itemProvider) })
  }
}

extension PhoneChatFilePicker: UIDocumentPickerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    // These are copies already.
    for url in urls.dropFirst(ChatFileDraft.maximumFiles) { try? FileManager.default.removeItem(at: url) }
    finish(urls.map { url in { (try Copies.take(url, name: url.lastPathComponent, moving: true), url.lastPathComponent) } })
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish([]) }
}

extension PhoneChatFilePicker: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
  func imagePickerController(_ picker: UIImagePickerController,
                             didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
    picker.dismiss(animated: true)
    guard let photo = info[.originalImage] as? UIImage else { finish([]); return }
    let name = "Photo \(Copies.time()).jpg"
    finish([{ (try Copies.write(photo.jpegData(compressionQuality: 0.9), name: name), name) }])
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    finish([])
  }
}

extension PhoneChatFilePicker: UIAdaptivePresentationControllerDelegate {
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish([]) }
}

/// This app's own copies of picked files, until their messages are sent. Not for the main thread.
enum PhoneChatFileCopies {
  static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-files")

  /// The copies an earlier run left.
  static func removeLeftovers() {
    for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
      try? FileManager.default.removeItem(at: url)
    }
  }

  static func newFile() throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent(UUID().uuidString)
  }

  static func write(_ bytes: Data?, name: String) throws -> URL {
    guard let bytes, let copy = try? newFile(), (try? bytes.write(to: copy)) != nil else { throw ChatFileDraft.Refusal.unreadable(name) }
    return copy
  }

  /// `moving` a file that is this app's own already; one that can't be sent is then removed.
  static func take(_ url: URL, name: String, moving: Bool) throws -> URL {
    do {
      let found = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
      if found.isDirectory == true { throw ChatFileDraft.Refusal.folder(name) }
      if UInt64(found.fileSize ?? 0) > ChatFileDraft.limits.fileBytes { throw ChatFileDraft.Refusal.tooBig(name) }
      let copy = try newFile()
      if moving { try FileManager.default.moveItem(at: url, to: copy) } else { try FileManager.default.copyItem(at: url, to: copy) }
      return copy
    } catch {
      if moving { try? FileManager.default.removeItem(at: url) }
      throw error as? ChatFileDraft.Refusal ?? .unreadable(name)
    }
  }

  static func draft(_ copy: URL, name: String) throws -> ChatFileDraft {
    let picture = jpeg(copy), url = picture ?? copy
    let isNamedJPEG = UTType(filenameExtension: (name as NSString).pathExtension) == .jpeg
    do {
      return try ChatFileDraft(url, name: picture == nil || isNamedJPEG ? name : (name as NSString).deletingPathExtension + ".jpg",
        isCopy: true)
    } catch {
      try? FileManager.default.removeItem(at: url)
      throw error
    }
  }

  /// Most agents can't read Apple's HEIC.
  private static func jpeg(_ file: URL) -> URL? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }), isApples(type),
          let url = try? newFile(),
          let target = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImageFromSource(target, source, CGImageSourceGetPrimaryImageIndex(source),
      [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(target) else { try? FileManager.default.removeItem(at: url); return nil }
    try? FileManager.default.removeItem(at: file)
    return url
  }

  private static func isApples(_ type: UTType) -> Bool { type.conforms(to: .heic) || type.conforms(to: .heif) }

  /// Which of a photo's or video's representations to take.
  static func photo(_ identifiers: [String]) -> UTType? {
    let types = identifiers.compactMap { UTType($0) }, pictures = types.filter { $0.conforms(to: .image) }
    return pictures.first { !isApples($0) } ?? pictures.first ?? types.first { $0.conforms(to: .movie) }
  }

  /// Which representation of something copied to take as a file, if it is one: copied words are pasted as words.
  static func pasted(_ identifiers: [String]) -> UTType? {
    let types = identifiers.compactMap { UTType($0) }
    guard !types.contains(where: { $0.conforms(to: .text) }) else { return nil }
    return photo(identifiers) ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
  }

  /// A photo's own name comes without its ending.
  static func name(_ name: String, type: UTType, file: URL?) -> String {
    if UTType(filenameExtension: (name as NSString).pathExtension) == type { return name }
    if let ending = file?.pathExtension, !ending.isEmpty { return name + "." + ending }
    return type.preferredFilenameExtension.map { name + "." + $0 } ?? name
  }

  static func time(_ date: Date = Date()) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH.mm.ss"
    return format.string(from: date)
  }
}

/// A file of a chat in the system's Quick Look, whose Share button gives it to other apps.
final class PhoneFilePreview: QLPreviewController, QLPreviewControllerDataSource {
  private let file: URL

  init(_ file: URL) {
    self.file = file
    super.init(nibName: nil, bundle: nil)
    dataSource = self
    navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
      self?.dismiss(animated: true)
    })
  }

  required init?(coder: NSCoder) { nil }

  /// `id` is the file's. False when this phone doesn't have it.
  static func open(_ id: String, from presenter: UIViewController) -> Bool {
    guard let file = ChatPictures.original(id) else { return false }
    // Tapped twice.
    if (presenter as? UINavigationController)?.viewControllers.first is PhoneFilePreview { return true }
    // Alone, it shows no name and no buttons over a picture until a tap.
    let screen = UINavigationController(rootViewController: PhoneFilePreview(file))
    screen.modalPresentationStyle = .fullScreen
    presenter.present(screen, animated: true)
    return true
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { file as NSURL }
}

/// How far each message's files are, beside the workspace: a whole snapshot for each percent would be too much.
@MainActor
final class PhoneFileProgress: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private var shown: [String: Int] = [:]

  func show(_ messages: [ChatFileSender.Message]) {
    let next = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0.total == 0 ? 0 : Int($0.received * 100 / $0.total)) })
    for message in messages where next[message.id] != shown[message.id, default: 0] {
      sink?(["requestId": message.id, "sent": message.received, "total": message.total])
    }
    shown = next
  }

  /// A file that comes from its host.
  func show(_ coming: ChatFileFetcher.Shown?) {
    if let coming, let percent = coming.percent { sink?(["fileId": coming.id, "percent": percent]) }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events; return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

// MARK: - For Flutter

extension ChatFileDraft {
  var presentation: [String: Any] { Self.presentation(id: id, name: name, size: size, mediaType: mediaType, removed: false) }

  static func presentation(id: String, name: String, size: UInt64, mediaType: String, removed: Bool) -> [String: Any] {
    var row: [String: Any] = ["id": id, "name": name, "size": size, "mediaType": mediaType, "removed": removed]
    if mediaType.hasPrefix("image/") { row["picture"] = ChatPictures.url(id)?.path }
    return row
  }
}

extension AgentChatFile {
  var presentation: [String: Any] {
    // What is still on this phone opens.
    let isGone = removed == true && ChatPictures.original(file_id) == nil
    var row = ChatFileDraft.presentation(id: file_id, name: name, size: size, mediaType: media_type, removed: isGone)
    row["digest"] = digest
    return row
  }

  /// As Flutter has it.
  init?(_ row: [String: Any]) {
    guard let id = row["id"] as? String, let name = row["name"] as? String, let size = PhoneAgentWorkspace.counter(row["size"]),
          let type = row["mediaType"] as? String else { return nil }
    self.init(file_id: id, name: name, size: size, media_type: type, digest: row["digest"] as? String)
    if !isValid { return nil }
  }
}

extension ChatFileSender.Message {
  /// What of it shows in the chat, beside how far its files are.
  struct Shown: Equatable {
    let id: String
    let state: State
    let canCancel: Bool
    let isKept: Bool
    let isAskedBack: Bool
    let files: [String]
  }
  var shown: Shown {
    Shown(id: id, state: state, canCancel: canCancel, isKept: isKept, isAskedBack: isAskedBack, files: files.map(\.id))
  }

  /// `reached`: the message's host is connected.
  func presentation(reached: Bool) -> [String: Any] {
    var row: [String: Any] = ["requestId": id, "text": text, "files": files.map(\.presentation), "sent": received,
      "total": total, "canCancel": canCancel, "discussed": discussed]
    switch state {
    // A shell command doesn't wait for its host.
    case .sending: row["state"] = reached || isShell ? "sending" : "waiting"
    case .sent: row["state"] = isKept ? "kept" : "sent"
    case .queued: row["state"] = "queued"
    case .held: row["state"] = "held"
    case .menu: row["state"] = "menu"
    case .failed(let reason): (row["state"], row["detail"]) = ("failed", reason)
    case .back(let why): (row["state"], row["detail"]) = ("back", why)
    }
    return row
  }
}

extension AtemSessionClient {
  /// The messages the chat doesn't show yet: those that wait on the host, whichever device sent them, then this phone's
  /// own on their way.
  func sending(_ own: [ChatFileSender.Message], in target: AtemSessionTarget, _ chat: AtemSessionChat.Snapshot) -> [[String: Any]] {
    let own = own.filter { $0.target == target }, waiting = chat.status?.waiting
    let kept = chat.waiting.filter { message in
      message.text != nil && !chat.messages.contains { $0.requestId == message.requestId }
    }.prefix(32)
    return kept.map { message in
      let here = own.first { $0.requestID == message.requestId }
      var row: [String: Any] = ["requestId": here?.id ?? message.requestId, "text": message.text ?? "",
        "files": message.files.map(\.presentation), "sent": 0, "total": 0, "state": "kept",
        "canCancel": canReviewApprovals && here?.isAskedBack != true, "discussed": false]
      row["reason"] = waiting?.reason
      // It sends all that wait, so it stands under the last.
      row["anyway"] = message == kept.last && canReviewApprovals && waiting?.anyway == true && !isSendingAnyway(target)
      return row
    } + own.filter { message in !message.isAnothers && !kept.contains { $0.requestId == message.requestID } }
      .map { $0.presentation(reached: true) }
  }
}

extension AtemSessionTarget {
  var host: RemoteWorkHost { RemoteWorkHost(account: account_id, device: atem_device_id, trust: host_trust_gen) }

  /// As Flutter has it. `account` is the host's name for the owner, nil while it is away.
  init?(_ row: [String: Any], account: String?) {
    guard let owner = row["account"] as? String, let host = row["host"] as? String, let session = row["session"] as? String,
          let trust = PhoneAgentWorkspace.counter(row["trustGeneration"]), let process = row["processGeneration"] as? String else { return nil }
    self.init(account_id: account ?? owner, atem_device_id: host, host_trust_gen: trust, session_id: session, process_gen: process)
  }
}

extension Sequence<ChatFileSender.Message> {
  /// Chats that aren't open now, for the messages that wait in them.
  @MainActor
  func waitingChats(owner: String, reached: (AtemSessionTarget) -> Bool) -> [[String: Any]] {
    Dictionary(grouping: filter { !$0.isAnothers }, by: \.target).prefix(32).map { target, messages in
      ["target": PhoneAgentWorkspace.presentationTarget(target, owner: owner), "messages": [[String: Any]](), "loading": true,
       "earlier": "none", "canRetryChat": false, "sending": messages.map { $0.presentation(reached: reached(target)) }]
    }
  }
}
