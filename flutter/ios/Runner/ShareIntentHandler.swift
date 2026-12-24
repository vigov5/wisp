import Flutter
import UIKit

/// Bridges iOS shares onto the same `dev.vigov5.wisp/share_intent` channel
/// Android's ACTION_SEND uses, so the Dart side (`platform/share_intent.dart`)
/// needs no per-platform branch.
///
/// Two sources feed it:
///   - Files opened straight into the app ("Open in Wisp", `CFBundleDocumentTypes`),
///     arriving as scene URL contexts.
///   - The Share Extension, which cannot talk to us directly and instead drops
///     items into the shared App Group container for us to drain.
///
/// Delivery keys off whether Dart has taken its cold-start batch yet rather
/// than off launch timing: anything arriving before that is stashed and handed
/// over by `getInitialSharedFiles`, anything after is pushed live. Guessing
/// from "is this a cold start" would race the Dart handler, which isn't
/// installed until the first frame.
enum ShareIntentHandler {
  private static let channelName = "dev.vigov5.wisp/share_intent"

  /// Must match the App Group on both the app and the extension.
  static let appGroupIdentifier = "group.dev.vigov5.wisp"

  /// Directory inside the App Group container the extension drops shares into.
  static let dropBoxName = "SharedInbox"

  /// Where the extension builds a share before moving it to the drop box.
  static let stagingName = "SharedInboxStaging"

  /// Reserved filename the extension uses for a plain-text/URL share.
  static let textMarkerName = "_wisp_shared_text.txt"

  /// Cache subdirectory holding our copies of shared items.
  private static let cacheDirName = "wisp_shared"

  private static var channel: FlutterMethodChannel?
  private static var pendingFiles: [String] = []
  private static var pendingText: String?

  /// Set once Dart has drained the cold-start batch; from then on new shares
  /// are pushed over the channel instead of stashed.
  private static var initialDrained = false

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "getInitialSharedFiles":
        initialDrained = true
        let files = pendingFiles
        pendingFiles = []
        result(files)
      case "getInitialSharedText":
        initialDrained = true
        let text = pendingText
        pendingText = nil
        result(text)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Handles URLs delivered by the scene, cold or warm.
  ///
  /// A `wisp://` URL is the Share Extension nudging us awake rather than a
  /// document — it carries no payload, the items are waiting in the App Group
  /// drop box.
  static func handle(urls: [URL]) {
    var paths: [String] = []
    var wakeFromExtension = false
    for url in urls {
      if url.isFileURL {
        if let path = copyIntoCache(url) { paths.append(path) }
      } else if url.scheme == "wisp" {
        wakeFromExtension = true
      }
    }
    deliver(files: paths, text: nil)
    if wakeFromExtension { drainAppGroupDropBox() }
  }

  /// Moves anything the Share Extension left in the App Group container into
  /// our own cache and delivers it.
  ///
  /// Called on every scene activation, not just on the `wisp://` wake: the
  /// extension's attempt to foreground us is best-effort, so a share may well
  /// be sitting here from a session where the user never got bounced over.
  static func drainAppGroupDropBox() {
    // First, since the guards below bail out whenever the drop box is absent —
    // which is the common case, and the cache still needs collecting.
    purgeStaleCache()
    let fileManager = FileManager.default
    guard
      let container = fileManager.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    else { return }

    let dropBox = container.appendingPathComponent(dropBoxName, isDirectory: true)
    guard
      let batches = try? fileManager.contentsOfDirectory(
        at: dropBox, includingPropertiesForKeys: nil)
    else { return }

    var paths: [String] = []
    var texts: [String] = []
    // Oldest first, so multiple queued shares keep their order.
    for batch in batches.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      guard
        let items = try? fileManager.contentsOfDirectory(
          at: batch, includingPropertiesForKeys: nil)
      else { continue }
      var failed = false
      for item in items {
        if item.lastPathComponent == textMarkerName,
          let text = try? String(contentsOf: item, encoding: .utf8)
        {
          texts.append(text)
        } else if let path = copyIntoCache(item) {
          paths.append(path)
        } else {
          failed = true
          continue
        }
        // Delivered: drop it so the next activation doesn't deliver it again.
        try? fileManager.removeItem(at: item)
      }
      // An item that could not be copied (a full disk, say) stays for the next
      // activation, but not forever.
      if !failed || isStale(batch) {
        try? fileManager.removeItem(at: batch)
      }
    }

    let text = texts.joined(separator: "\n")
    // A draft holds either files or text, so text shared next to files travels
    // as a file.
    if !paths.isEmpty, !text.isEmpty, let path = writeTextFile(text) {
      deliver(files: paths + [path], text: nil)
    } else {
      deliver(files: paths, text: text)
    }
  }

  /// Drops shared copies older than a day.
  ///
  /// Nothing else ever deletes them: the paths are handed to Dart and have to
  /// outlive the send, so they can't be cleaned on delivery. Without this the
  /// cache just grows — a few shared videos or an 18 MB .ipa each time adds up.
  private static func purgeStaleCache() {
    let fileManager = FileManager.default
    var roots = [
      fileManager.temporaryDirectory.appendingPathComponent(cacheDirName, isDirectory: true)
    ]
    // iOS can kill the extension mid-copy, leaving a half-built share behind.
    if let container = fileManager.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    {
      roots.append(container.appendingPathComponent(stagingName, isDirectory: true))
    }
    for root in roots {
      let batches =
        (try? fileManager.contentsOfDirectory(
          at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
      for batch in batches where isStale(batch) {
        try? fileManager.removeItem(at: batch)
      }
    }
  }

  private static func isStale(_ url: URL) -> Bool {
    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
      .contentModificationDate
    guard let modified = modified else { return false }
    return modified < Date(timeIntervalSinceNow: -24 * 60 * 60)
  }

  private static func writeTextFile(_ text: String) -> String? {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(cacheDirName, isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let file = directory.appendingPathComponent("Shared text.txt")
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try text.write(to: file, atomically: true, encoding: .utf8)
      return file.path
    } catch {
      NSLog("[wisp] could not keep shared text: \(error)")
      return nil
    }
  }

  private static func deliver(files: [String], text: String?) {
    if !files.isEmpty {
      if initialDrained, let channel = channel {
        channel.invokeMethod("onSharedFiles", arguments: files)
      } else {
        pendingFiles.append(contentsOf: files)
      }
    }
    guard let text = text, !text.isEmpty else { return }
    if initialDrained, let channel = channel {
      channel.invokeMethod("onSharedText", arguments: text)
    } else {
      pendingText = [pendingText, text].compactMap { $0 }.joined(separator: "\n")
    }
  }

  /// Copies an incoming item into an app-owned cache directory and returns the
  /// copy's path.
  ///
  /// The original may live outside our sandbox (an in-place open, which needs
  /// security-scoped access) or in `Documents/Inbox` (a copy iOS made for us,
  /// which is ours to delete). Either way the sender only guarantees the URL
  /// for the duration of this call, so taking our own copy is what makes the
  /// path safe to hand to Dart.
  private static func copyIntoCache(_ url: URL) -> String? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer {
      if scoped { url.stopAccessingSecurityScopedResource() }
    }

    let fileManager = FileManager.default
    // One directory per item: two shares can carry the same filename, and a
    // flat directory would silently overwrite the first.
    let destinationDir = fileManager.temporaryDirectory
      .appendingPathComponent(cacheDirName, isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let destination = destinationDir.appendingPathComponent(url.lastPathComponent)

    do {
      try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
      try fileManager.copyItem(at: url, to: destination)
    } catch {
      NSLog("[wisp] could not copy shared item \(url.lastPathComponent): \(error)")
      return nil
    }

    // iOS hands "copy" style opens to us in Documents/Inbox and never cleans
    // that up itself, so drop the original now that we hold our own copy.
    if url.path.contains("/Documents/Inbox/") {
      try? fileManager.removeItem(at: url)
    }
    return destination.path
  }
}
