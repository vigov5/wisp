import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Registered against the same registry as the plugins so shares handed to
    // the scene have a channel to arrive on. Cold-start shares are stashed
    // natively until Dart asks for them, so registration order doesn't matter.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WispShareIntent") {
      ShareIntentHandler.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WispTransferKeepalive") {
      TransferKeepalive.register(messenger: registrar.messenger())
    }
  }
}

/// Keeps a transfer going when nobody touches the phone. iOS suspends the app
/// once the screen locks, which drops the connection.
enum TransferKeepalive {
  private static var task = UIBackgroundTaskIdentifier.invalid

  static func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(
      name: "dev.vigov5.wisp/transfer_keepalive", binaryMessenger: messenger
    ).setMethodCallHandler { call, result in
      switch call.method {
      case "start":
        let arguments = call.arguments as? [String: Any]
        start(keepScreenOn: arguments?["keepScreenOn"] as? Bool ?? false)
        result(nil)
      case "stop":
        stop()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  static func start(keepScreenOn: Bool) {
    UIApplication.shared.isIdleTimerDisabled = keepScreenOn
    guard task == .invalid else { return }
    // About 30 seconds after leaving the app: enough to finish a short transfer
    // or to answer a message and come back.
    task = UIApplication.shared.beginBackgroundTask(withName: "transfer") { endTask() }
  }

  static func stop() {
    UIApplication.shared.isIdleTimerDisabled = false
    endTask()
  }

  private static func endTask() {
    guard task != .invalid else { return }
    UIApplication.shared.endBackgroundTask(task)
    task = .invalid
  }
}
