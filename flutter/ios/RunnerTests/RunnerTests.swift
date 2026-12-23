import Flutter
import UIKit
import XCTest

@testable import Runner

/// Records what `ShareIntentHandler` sends to Dart.
private final class RecordingMessenger: NSObject, FlutterBinaryMessenger {
  private var handler: FlutterBinaryMessageHandler?
  private(set) var calls: [FlutterMethodCall] = []

  var files: [String] {
    calls.filter { $0.method == "onSharedFiles" }
      .flatMap { $0.arguments as? [String] ?? [] }
  }
  var texts: [String] {
    calls.filter { $0.method == "onSharedText" }.compactMap { $0.arguments as? String }
  }

  func call(_ method: String) {
    let message = FlutterStandardMethodCodec.sharedInstance().encode(
      FlutterMethodCall(methodName: method, arguments: nil))
    handler?(message) { _ in }
  }

  func send(onChannel channel: String, message: Data?) {
    send(onChannel: channel, message: message, binaryReply: nil)
  }

  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    guard let message = message else { return }
    calls.append(FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message))
  }

  func setMessageHandlerOnChannel(
    _ channel: String, binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection {
    self.handler = handler
    return 0
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
}

/// Stands in for the share sheet.
private final class FakeExtensionContext: NSExtensionContext {
  private let items: [Any]
  let done = XCTestExpectation(description: "extension finished")

  init(_ attachments: [NSItemProvider]) {
    let item = NSExtensionItem()
    item.attachments = attachments
    items = [item]
    super.init()
  }

  override var inputItems: [Any] { items }
  override func completeRequest(
    returningItems items: [Any]?, completionHandler: ((Bool) -> Void)? = nil
  ) {
    done.fulfill()
  }
  override func cancelRequest(withError error: Error) {
    XCTFail("extension cancelled: \(error)")
    done.fulfill()
  }
}

private final class TestShareViewController: ShareViewController {
  var context: FakeExtensionContext?
  override var extensionContext: NSExtensionContext? { context }
}

/// Runs in the simulator, inside the Runner app, so the App Group is real.
class ShareTests: XCTestCase {
  private let fileManager = FileManager.default
  private var messenger: RecordingMessenger!
  private var scratch: URL!
  private var dropBox: URL!

  override func setUpWithError() throws {
    let container = try XCTUnwrap(
      fileManager.containerURL(
        forSecurityApplicationGroupIdentifier: ShareIntentHandler.appGroupIdentifier),
      "the test host has no App Group")
    dropBox = container.appendingPathComponent(ShareIntentHandler.dropBoxName)
    try? fileManager.removeItem(at: dropBox)
    scratch = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)

    messenger = RecordingMessenger()
    ShareIntentHandler.register(messenger: messenger)
    messenger.call("getInitialSharedFiles")
    messenger.call("getInitialSharedText")
  }

  override func tearDown() {
    try? fileManager.removeItem(at: dropBox)
    try? fileManager.removeItem(at: scratch)
  }

  private func write(_ content: String, to path: String, in root: URL) throws -> URL {
    let url = root.appendingPathComponent(path)
    try fileManager.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try content.write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  private func contents(_ paths: [String]) -> [String] {
    paths.map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "<missing>" }
  }

  // MARK: "Open in Wisp"

  func testOpenedFilesWithTheSameNameAreBothDelivered() throws {
    let first = try write("one", to: "a/photo.jpg", in: scratch)
    let second = try write("two", to: "b/photo.jpg", in: scratch)

    ShareIntentHandler.handle(urls: [first, second])

    XCTAssertEqual(contents(messenger.files), ["one", "two"])
    XCTAssertEqual(messenger.files.map { ($0 as NSString).lastPathComponent }, ["photo.jpg", "photo.jpg"])
  }

  func testOpenedFileOutlivesTheOriginal() throws {
    let original = try write("data", to: "name with space é.txt", in: scratch)

    ShareIntentHandler.handle(urls: [original])
    try fileManager.removeItem(at: original)

    XCTAssertEqual(contents(messenger.files), ["data"])
  }

  func testInboxCopyIsRemoved() throws {
    let documents = try XCTUnwrap(
      fileManager.urls(for: .documentDirectory, in: .userDomainMask).first)
    let inbox = try write("data", to: "Inbox/report.pdf", in: documents)

    ShareIntentHandler.handle(urls: [inbox])

    XCTAssertEqual(contents(messenger.files), ["data"])
    XCTAssertFalse(fileManager.fileExists(atPath: inbox.path))
  }

  // MARK: Draining what the extension left

  func testQueuedSharesArriveOnceAndInOrder() throws {
    _ = try write("late", to: "0000000000002-B/b.txt", in: dropBox)
    _ = try write("early", to: "0000000000001-A/a.txt", in: dropBox)

    ShareIntentHandler.handle(urls: [URL(string: "wisp://share")!])
    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertEqual(contents(messenger.files), ["early", "late"])
  }

  func testQueuedTextIsDeliveredAsText() throws {
    _ = try write(
      "https://example.com", to: "0000000000001-A/\(ShareIntentHandler.textMarkerName)",
      in: dropBox)

    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertEqual(messenger.texts, ["https://example.com"])
    XCTAssertEqual(messenger.files, [])
  }

  func testTwoQueuedTextsAreBothDelivered() throws {
    let marker = ShareIntentHandler.textMarkerName
    _ = try write("first", to: "0000000000001-A/\(marker)", in: dropBox)
    _ = try write("second", to: "0000000000002-B/\(marker)", in: dropBox)

    ShareIntentHandler.drainAppGroupDropBox()

    let delivered = messenger.texts.joined(separator: "\n")
    XCTAssertTrue(delivered.contains("first"), "got \(messenger.texts)")
    XCTAssertTrue(delivered.contains("second"), "got \(messenger.texts)")
  }

  func testShareThatCannotBeCopiedIsKeptForTheNextTry() throws {
    let item = try write("data", to: "0000000000001-A/locked.txt", in: dropBox)
    try fileManager.setAttributes([.posixPermissions: 0], ofItemAtPath: item.path)

    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertEqual(messenger.files, [])
    XCTAssertTrue(fileManager.fileExists(atPath: item.path))
  }

  func testTextSharedNextToAFileIsNotLost() throws {
    _ = try write("data", to: "0000000000001-A/a.txt", in: dropBox)
    _ = try write(
      "caption", to: "0000000000001-A/\(ShareIntentHandler.textMarkerName)", in: dropBox)

    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertEqual(contents(messenger.files), ["data", "caption"])
    XCTAssertEqual(messenger.texts, [])
  }

  func testOnlyStaleCopiesArePurged() throws {
    let cache = fileManager.temporaryDirectory.appendingPathComponent("wisp_shared")
    let stale = try write("old", to: "stale-\(UUID().uuidString)/a.txt", in: cache)
    let fresh = try write("new", to: "fresh-\(UUID().uuidString)/a.txt", in: cache)
    try fileManager.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -25 * 60 * 60)],
      ofItemAtPath: stale.deletingLastPathComponent().path)

    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertFalse(fileManager.fileExists(atPath: stale.path))
    XCTAssertTrue(fileManager.fileExists(atPath: fresh.path))
  }

  func testAbandonedHalfBuiltSharesArePurgedNotDelivered() throws {
    let staging = dropBox.deletingLastPathComponent()
      .appendingPathComponent(ShareIntentHandler.stagingName)
    let stale = try write("half", to: "stale-\(UUID().uuidString)/a.txt", in: staging)
    let copying = try write("half", to: "copying-\(UUID().uuidString)/a.txt", in: staging)
    defer { try? fileManager.removeItem(at: copying.deletingLastPathComponent()) }
    try fileManager.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -25 * 60 * 60)],
      ofItemAtPath: stale.deletingLastPathComponent().path)

    ShareIntentHandler.drainAppGroupDropBox()

    XCTAssertFalse(fileManager.fileExists(atPath: stale.path))
    XCTAssertTrue(fileManager.fileExists(atPath: copying.path))
    XCTAssertEqual(messenger.files, [])
  }

  // MARK: Transfers

  func testScreenStaysOnOnlyWhileTransferring() {
    TransferKeepalive.start(keepScreenOn: true)
    XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)

    TransferKeepalive.stop()
    XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
  }

  func testScreenMaySleepWhenTheSettingIsOff() {
    TransferKeepalive.start(keepScreenOn: false)
    XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    TransferKeepalive.stop()
  }

  // MARK: Share Extension, end to end

  private func shareThroughExtension(_ attachments: [NSItemProvider]) {
    let context = FakeExtensionContext(attachments)
    let controller = TestShareViewController()
    controller.context = context
    controller.loadViewIfNeeded()
    wait(for: [context.done], timeout: 25)
    ShareIntentHandler.drainAppGroupDropBox()
  }

  func testExtensionPassesAFileThrough() throws {
    let file = try write("data", to: "notes.pdf", in: scratch)

    shareThroughExtension([try XCTUnwrap(NSItemProvider(contentsOf: file))])

    XCTAssertEqual(contents(messenger.files), ["data"])
    XCTAssertEqual((messenger.files.first as NSString?)?.lastPathComponent, "notes.pdf")
  }

  func testExtensionPassesALinkThroughAsText() {
    let link = NSURL(string: "https://example.com/page")!

    shareThroughExtension([NSItemProvider(object: link)])

    XCTAssertEqual(messenger.texts, ["https://example.com/page"])
    XCTAssertEqual(messenger.files, [])
  }

  func testExtensionPassesPlainTextThrough() {
    shareThroughExtension([NSItemProvider(object: "xin chào 👋" as NSString)])

    XCTAssertEqual(messenger.texts, ["xin chào 👋"])
  }

  func testExtensionKeepsFilesWithTheSameName() throws {
    let first = try write("one", to: "a/photo.jpg", in: scratch)
    let second = try write("two", to: "b/photo.jpg", in: scratch)

    shareThroughExtension([
      try XCTUnwrap(NSItemProvider(contentsOf: first)),
      try XCTUnwrap(NSItemProvider(contentsOf: second)),
    ])

    XCTAssertEqual(contents(messenger.files).sorted(), ["one", "two"])
  }

  func testExtensionKeepsEveryLink() {
    shareThroughExtension([
      NSItemProvider(object: NSURL(string: "https://example.com/1")!),
      NSItemProvider(object: NSURL(string: "https://example.com/2")!),
    ])

    let delivered = messenger.texts.joined(separator: "\n")
    XCTAssertTrue(delivered.contains("/1"), "got \(messenger.texts)")
    XCTAssertTrue(delivered.contains("/2"), "got \(messenger.texts)")
  }
}
