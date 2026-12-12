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
    // Avora's own iPhone code: tap to pay (Core NFC) and saving receipts.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AvoraNfcPlugin") {
      AvoraNfcPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AvoraFilesPlugin") {
      AvoraFilesPlugin.register(with: registrar)
    }
  }
}
