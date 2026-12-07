import Flutter
import UIKit
import Network

private final class RecapNetworkPath: NSObject, FlutterStreamHandler {
  private var monitor: NWPathMonitor?
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    monitor?.cancel()
    let active = NWPathMonitor()
    monitor = active
    active.pathUpdateHandler = { [weak self, weak active] path in
      DispatchQueue.main.async {
        guard let active = active, self?.monitor === active else { return }
        events(path.status == .satisfied)
      }
    }
    active.start(queue: DispatchQueue(label: "zhidu.recap.network"))
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    monitor?.cancel()
    monitor = nil
    return nil
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    FlutterEventChannel(name: "zhidu/recap_network_path", binaryMessenger: messenger)
      .setStreamHandler(RecapNetworkPath())
    let channel = FlutterMethodChannel(name: "zhidu/local_sync_diagnostics", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "getAppInfo" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result([
        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
        "build_number": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
      ])
    }
  }
}
