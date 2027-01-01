import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Menubar

@MainActor
final class ChatFileBoxTests: XCTestCase {
    private final class Prompt { var text = "" }
    private var folder: URL!
    private var kept: (copies: URL, pictures: URL)!
    private let prompt = Prompt()
    private lazy var box = ChatFileBox(prompt: Binding { [prompt] in prompt.text } set: { [prompt] in prompt.text = $0 }, sender: ChatFileSender())
    private let target = AtemSessionTarget(account_id: "account-a", atem_device_id: "host-a", host_trust_gen: 1,
        session_id: "ses-aaaaaaaaaaaa", process_gen: "22222222-2222-4222-8222-222222222222")
    private let offline = AtemSessionClient(context: { nil }, send: { _, _ in false }, openChannel: { _ in })

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        kept = (ChatFileSource.folder, ChatPictures.folder)
        (ChatFileSource.folder, ChatPictures.folder) = (folder.appendingPathComponent("copies"), folder.appendingPathComponent("pictures"))
    }

    override func tearDown() async throws {
        (ChatFileSource.folder, ChatPictures.folder) = kept
        try FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ data: Data = Data("text".utf8)) throws -> ChatFileSource {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return ChatFileSource(url)
    }

    private func png(_ type: NSBitmapImageRep.FileType = .png) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 20, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    private var copies: [String] { (try? FileManager.default.contentsOfDirectory(atPath: ChatFileSource.folder.path)) ?? [] }

    private func settle(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done())
    }

    func testFilesKeepTheirOrderAndTheRestSaysWhyNot() async throws {
        let slow = ChatFileSource { try await Task.sleep(for: .milliseconds(80)); return .init(url: self.folder.appendingPathComponent("slow.txt")) }
        _ = try file("slow.txt")
        let big = folder.appendingPathComponent("database-backup.tar")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        try FileHandle(forWritingTo: big).truncate(atOffset: 52_428_801)
        box.add([slow, ChatFileSource(big)])
        box.add([try file("b.txt"), ChatFileSource(folder.appendingPathComponent("gone.txt")), ChatFileSource(folder)])
        XCTAssertEqual(box.reading, 5)
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["slow.txt", "b.txt"])
        XCTAssertEqual(box.notes, ["database-backup.tar is too big. A file can have up to 50 MB.", "gone.txt can’t be read.",
            "\(folder.lastPathComponent) is a folder. Compress it first, then add the file."])

        box.add(try (1...10).map { try file("\($0).txt") })
        XCTAssertEqual(box.notes, [])
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["slow.txt", "b.txt"] + (1...8).map { "\($0).txt" })
        XCTAssertEqual(box.notes, ["A message can have up to 10 files."])
        box.remove(box.drafts[1].id)
        XCTAssertEqual(box.drafts.count, 9)
        XCTAssertEqual(box.notes, [])
    }

    func testAFileThatWaitsInTheBoxOpens() async throws {
        var opened: [URL] = [], hasApp = true
        box.openFile = { opened.append($0); return hasApp }
        box.add([try file("notes.txt"), try file("IMG_0412.HEIC", heic)])
        try await settle { box.reading == 0 }
        let (notes, photo) = (ChatFileItem(box.drafts[0]), ChatFileItem(box.drafts[1]))
        box.open(notes); box.open(photo)
        XCTAssertEqual(opened.map(\.lastPathComponent), ["notes.txt", "IMG_0412.jpg"])
        XCTAssertEqual(try Data(contentsOf: opened[0]), Data("text".utf8))
        XCTAssertEqual(box.notes, [])
        XCTAssertEqual(box.drafts.count, 2)

        hasApp = false
        box.open(notes)
        XCTAssertEqual(box.notes, ["No app on this Mac can open this file."])
        box.remove(notes.id); box.reset()
        XCTAssertEqual(box.notes, [])
        for file in [notes, photo] {
            box.open(file)
            XCTAssertEqual(box.notes, ["Original file not found"], "it wasn't sent")
        }
        XCTAssertEqual(opened.count, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path), "the owner's file stays")
    }

    /// 64 by 32 pixels, to be shown turned to 32 by 64.
    private let heic = Data(base64Encoded: """
        AAAAJGZ0eXBoZWljAAAAAG1pZjFNaVBybWlhZk1pSEJoZWljAAABhm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAAJGRpbmYA\
        AAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAADnBpdG0AAAAAAAEAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABodmMxAAAAAOZpcHJwAAAAxWlw\
        Y28AAAATY29scm5jbHgAAgACAAaAAAAADGNsbGkAywBAAAAAFGlzcGUAAAAAAAAAQAAAACAAAAAJaXJvdAMAAAAQcGl4aQAAAAADCAgIAAAAcWh2Y0MBA3AA\
        AACwAAAAAAAe8AD8/fj4AAALA6AAAQAXQAEMAf//A3AAAAMAsAAAAwAAAwAecCShAAEAI0IBAQNwAAADALAAAAMAAAMAHqAUIEHBjCOIe5FlU3AgIGAIogAB\
        AAlEAcBiiyEBTJAAAAAZaXBtYQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAboAAAAxAAAAAW1kYXQAAAAAAAAAQQAAAC0oAa+i\
        3u/uv/0Tb/Anpble9LSYWYSdg0H7PV2MbZZE6y5a1qa38f2AESfDZuA=
        """)!

    func testAHEICPictureGoesAsJPEG() async throws {
        // Some apps name one JPEG.
        box.add([try file("IMG_0412.HEIC", heic), try file("photo.jpeg", heic), try file("shot.png", try png())])
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["IMG_0412.jpg", "photo.jpeg", "shot.png"])
        XCTAssertEqual(box.drafts.map(\.mediaType), ["image/jpeg", "image/jpeg", "image/png"])
        XCTAssertEqual(box.drafts.map(\.isCopy), [true, true, false])
        for draft in box.drafts.prefix(2) {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(draft.url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        }
        let small = try XCTUnwrap(ChatPictures.image(ChatFileItem(box.drafts[0])))
        XCTAssertEqual(small.size, NSSize(width: 32, height: 64), "it stands as it was taken")
    }

    func testAPastedPictureIsAScreenshotsPNG() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(try png(.tiff), forType: .tiff)
        box.add(ChatFileSource.read(board))
        try await settle { box.reading == 0 }
        let draft = try XCTUnwrap(box.drafts.first)
        XCTAssertNotNil(draft.name.wholeMatch(of: #/Screenshot \d{4}-\d\d-\d\d at \d{1,2}\.\d\d\.\d\d (AM|PM)\.png/#), draft.name)
        XCTAssertEqual(draft.mediaType, "image/png")
        XCTAssertEqual(try Data(contentsOf: draft.url).prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertEqual(copies.count, 1)
        box.remove(draft.id)
        XCTAssertEqual(copies, [], "its copy goes with it")
    }

    func testAPhotoFromTheChooserIsCopied() async throws {
        let provider = NSItemProvider(), data = try png()
        provider.suggestedName = "IMG_0001"
        let source = folder.appendingPathComponent("IMG_0001.png")
        try data.write(to: source)
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in done(source, false, nil); return nil }
        let failing = NSItemProvider()
        failing.suggestedName = "IMG_0002"
        failing.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            done(nil, false, CocoaError(.fileReadUnknown)); return nil
        }
        box.add([ChatFileSource(photo: provider), ChatFileSource(photo: failing), try file("after.txt")])
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["IMG_0001.png", "after.txt"])
        XCTAssertEqual(box.drafts.map(\.isCopy), [true, false])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(box.drafts.first).url), data)
        XCTAssertEqual(box.notes, ["IMG_0002 can’t be read."])
    }

    func testAClosedChatLetsGoOfItsFiles() async throws {
        let copy = folder.appendingPathComponent("late.txt")
        let late = ChatFileSource {
            try await Task.sleep(for: .milliseconds(50))
            try Data("late".utf8).write(to: copy)
            return .init(url: copy, isCopy: true)
        }
        box.add([try file("a.heic", heic)])
        try await settle { box.reading == 0 }
        XCTAssertEqual(copies.count, 1)
        box.add([late, late])
        box.reset()
        XCTAssertEqual(copies, [])
        XCTAssertEqual(box.reading, 0)
        box.add([try file("next.txt")])
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["next.txt"], "nothing waits for the last chat's")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(box.drafts.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))

        try FileManager.default.createDirectory(at: ChatFileSource.folder, withIntermediateDirectories: true)
        try Data().write(to: ChatFileSource.folder.appendingPathComponent("left"))
        ChatFileSource.removeLeftovers()
        XCTAssertEqual(copies, [])
    }

    func testCancelGivesTextAndFilesBack() async throws {
        box.add(try (1...3).map { try file("\($0).txt") })
        try await settle { box.reading == 0 }
        prompt.text = "Look at these"
        box.send(to: target, through: offline)
        XCTAssertEqual(prompt.text, "")
        XCTAssertEqual(box.drafts, [])
        let id = try XCTUnwrap(box.sender.messages(for: target).first?.id)
        prompt.text = "And one more"
        box.add([try file("4.txt")])
        try await settle { box.reading == 0 }
        box.cancel(id, through: nil)
        XCTAssertEqual(prompt.text, "Look at these\nAnd one more")
        XCTAssertEqual(box.drafts.map(\.name), ["1.txt", "2.txt", "3.txt", "4.txt"])
        XCTAssertTrue(box.sender.messages.isEmpty)

        prompt.text = String(repeating: "a", count: 32_769)
        box.send(to: target, through: offline)
        XCTAssertEqual(box.notes, ["This message is too long."])
        XCTAssertEqual(box.drafts.count, 4)
        prompt.text = ""
        box.send(to: target, through: offline)
        box.add(try (5...12).map { try file("\($0).txt") })
        try await settle { box.reading == 0 }
        box.cancel(try XCTUnwrap(box.sender.messages.first?.id), through: nil)
        XCTAssertEqual(box.drafts.map(\.name), (1...10).map { "\($0).txt" })
        XCTAssertEqual(box.notes, [ChatFileBox.tooMany])
        XCTAssertEqual(prompt.text, "")
    }

    func testAnAgentsCommandGoesWithItsFilesAndComesBackWithTwoSlashes() async throws {
        box.add([try file("1.txt")])
        try await settle { box.reading == 0 }
        prompt.text = "//links"
        XCTAssertEqual(box.send(to: target, through: offline), "/links")
        XCTAssertEqual(box.sender.messages.first?.text, "/links")
        box.cancel(try XCTUnwrap(box.sender.messages.first?.id), through: nil)
        XCTAssertEqual(prompt.text, "//links")
        prompt.text = String(repeating: "a", count: 32_769)
        XCTAssertNil(box.send(to: target, through: offline), "what stays in the box wasn't said")
    }

    func testACanvasGoesAfterTheFilesAndNeedsRoom() async throws {
        let picture = try await ChatFileSource(name: "Canvas.png") { [data = try png()] in data }.draft(), list = try await ChatFileSource(text: "{}", name: "Canvas.json").draft()
        XCTAssertEqual([picture.name, picture.mediaType, list.name], ["Canvas.png", "image/png", "Canvas.json"])
        box.add(try (1...9).map { try file("\($0).txt") })
        try await settle { box.reading == 0 }
        prompt.text = "Like this"
        XCTAssertNil(box.send([picture, list], to: target, through: offline))
        XCTAssertEqual(box.notes, [ChatFileBox.tooMany])
        XCTAssertEqual(box.drafts.count, 9)
        XCTAssertEqual(prompt.text, "Like this")
        box.remove(box.drafts[8].id)
        XCTAssertEqual(box.send([picture, list], to: target, through: offline), "Like this")
        XCTAssertEqual(box.sender.messages.first?.files.map(\.name), (1...8).map { "\($0).txt" } + ["Canvas.png", "Canvas.json"])
        XCTAssertEqual(box.sender.messages.count, 1)
        XCTAssertEqual(box.drafts, [])
        XCTAssertEqual(prompt.text, "")

        XCTAssertEqual(box.send([picture, list], to: target, through: offline), "", "it needs no words")
        box.cancel(try XCTUnwrap(box.sender.messages.last?.id), through: nil)
        XCTAssertEqual(box.drafts.map(\.name), ["Canvas.png", "Canvas.json"])
        box.remove(picture.id)
        XCTAssertEqual(box.drafts, [], "the list goes with its picture")
        do { _ = try await ChatFileSource(name: "Canvas.png") { nil }.draft(); XCTFail("no picture") } catch {
            XCTAssertEqual(error.localizedDescription, "The picture can’t be read.")
        }
    }

    func testAFileReadWhileAMessageComesBackFindsNoRoom() async throws {
        box.add(try (1...10).map { try file("\($0).txt") })
        try await settle { box.reading == 0 }
        box.send(to: target, through: offline)
        let copy = folder.appendingPathComponent("late.txt"), (ready, go) = AsyncStream<Void>.makeStream()
        try Data("late".utf8).write(to: copy)
        box.add([ChatFileSource { for await _ in ready { break }; return .init(url: copy, isCopy: true) }])
        try await Task.sleep(for: .milliseconds(50))
        box.cancel(try XCTUnwrap(box.sender.messages.first?.id), through: nil)
        go.yield()
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), (1...10).map { "\($0).txt" })
        XCTAssertEqual(box.notes, [ChatFileBox.tooMany])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    // MARK: - Drag

    /// Another app keeps its promise only in a real drag.
    private final class Promise: NSFilePromiseReceiver {
        let files: [Data?], delay: TimeInterval
        private(set) var folder: URL?
        init(_ files: Data?..., after delay: TimeInterval = 0) { (self.files, self.delay) = (files, delay); super.init() }
        required init?(pasteboardPropertyList: Any, ofType: NSPasteboard.PasteboardType) { nil }
        override var fileTypes: [String] { files.map { _ in "public.png" } }
        override var fileNames: [String] { files.indices.map { $0 == 0 ? "Beach.png" : "Beach \($0 + 1).png" } }
        override func receivePromisedFiles(atDestination folder: URL, options: [AnyHashable: Any] = [:], operationQueue: OperationQueue,
                                           reader: @escaping (URL, Error?) -> Void) {
            self.folder = folder
            for (name, data) in zip(fileNames, files) {
                operationQueue.addOperation { [delay] in
                    Thread.sleep(forTimeInterval: delay)
                    let url = folder.appendingPathComponent(name)
                    try? data?.write(to: url)
                    reader(url, data == nil ? CocoaError(.fileWriteUnknown) : nil)
                }
            }
        }
    }

    func testAnotherAppWritesThePicturesOneDrags() async throws {
        let data = try png(), one = Promise(data), several = Promise(data, nil, data)
        box.add([try file("before.txt")] + ChatFileSource.promised([one, several]) + [try file("after.txt")])
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.drafts.map(\.name), ["before.txt", "Beach.png", "Beach.png", "Beach 3.png", "after.txt"])
        XCTAssertEqual(try Data(contentsOf: box.drafts[3].url), data)
        XCTAssertEqual(box.notes, ["Beach 2.png can’t be read."])
        XCTAssertEqual(one.folder, several.folder, "macOS wants one folder for a drag")
        XCTAssertEqual(copies.count, 3, "only the pictures are left in the folder")
    }

    func testAPictureThatComesTooLateIsNotKept() async throws {
        let patience = ChatFileSource.patience
        defer { ChatFileSource.patience = patience }
        ChatFileSource.patience = 0.05
        box.add(ChatFileSource.promised([Promise(try png(), after: 0.3)]))
        try await settle { box.reading == 0 }
        XCTAssertEqual(box.notes, ["Beach.png can’t be read."])
        XCTAssertEqual(copies.count, 1, "the other app hasn't written it yet")
        try await settle { copies.isEmpty }
        XCTAssertEqual(box.drafts, [])
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        init(_ board: NSPasteboard) { draggingPasteboard = board }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    private final class Names: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "Beach.png" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {}
    }

    func testFilesDropOnTheChat() async throws {
        let view = ChatDropView(), board = NSPasteboard.withUniqueName(), drag = Drag(board)
        defer { board.releaseGlobally() }
        var targeted: [Bool] = []
        view.targeted = { targeted.append($0) }
        view.add = { [box] in box.add($0) }
        _ = try file("notes.txt")
        board.clearContents()
        board.writeObjects([folder.appendingPathComponent("notes.txt") as NSURL])
        XCTAssertEqual(view.draggingEntered(drag), [], "the message box is off")
        XCTAssertFalse(view.performDragOperation(drag))
        view.isOn = true
        targeted = []
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        view.draggingExited(drag)
        XCTAssertEqual(targeted, [true, false])
        XCTAssertTrue(view.performDragOperation(drag))
        try await settle { box.reading == 0 && !box.drafts.isEmpty }

        board.clearContents()
        board.writeObjects([NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: Names())])
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertFalse(ChatFileSource.isOn(board), "nobody keeps a promise that is pasted")
        board.clearContents()
        board.setString("Words from the chat", forType: .string)
        XCTAssertEqual(view.draggingEntered(drag), [], "text is for the box below")
    }

    func testAPictureCopiedInABrowserIsPastedAsAPicture() throws {
        let board = NSPasteboard.withUniqueName(), picture = try png()
        defer { board.releaseGlobally() }
        for (text, isPicture) in [("https://example.com/beach.png", true), ("data:image/png;base64,AAAA", true),
                                  ("A1\tB1", false), ("See https://example.com/beach.png", false), ("Note: later", false)] {
            board.clearContents()
            board.setString(text, forType: .string)
            board.setData(picture, forType: .png)
            XCTAssertEqual(ChatFileSource.isOn(board), isPicture, text)
        }
    }
}
