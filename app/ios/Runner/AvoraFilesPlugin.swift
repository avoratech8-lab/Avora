import Flutter
import Photos
import UIKit

/// Saves receipts: the "avora/downloads" channel (see DeviceFileSaver in
/// lib/src/ui/receipt_share.dart). Images go to Photos; anything else, such
/// as a PDF, goes to the app's folder in the Files app (On My iPhone > Avora).
final class AvoraFilesPlugin: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "avora/downloads", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(AvoraFilesPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "save" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let args = call.arguments as? [String: Any]
    guard
      let bytes = (args?["bytes"] as? FlutterStandardTypedData)?.data,
      let name = args?["name"] as? String,
      let mime = args?["mime"] as? String
    else {
      result(FlutterError(code: "bad_args", message: "bytes, name and mime are needed", details: nil))
      return
    }
    if mime.hasPrefix("image/") {
      saveToPhotos(bytes, result: result)
    } else {
      saveToFiles(bytes, name: name, result: result)
    }
  }

  private func saveToPhotos(_ bytes: Data, result: @escaping FlutterResult) {
    // Add-only access: Avora can put receipts in Photos but never see the library.
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DispatchQueue.main.async {
          result(FlutterError(code: "denied", message: "Photos access was refused", details: nil))
        }
        return
      }
      PHPhotoLibrary.shared().performChanges({
        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: nil)
      }) { ok, error in
        DispatchQueue.main.async {
          if ok {
            result("Photos")
          } else {
            result(FlutterError(code: "failed", message: error?.localizedDescription, details: nil))
          }
        }
      }
    }
  }

  private func saveToFiles(_ bytes: Data, name: String, result: @escaping FlutterResult) {
    do {
      // Documents shows in the Files app because Info.plist sets
      // UIFileSharingEnabled and LSSupportsOpeningDocumentsInPlace.
      let dir = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      let safe = name.replacingOccurrences(of: "/", with: "-")
      let base = (safe as NSString).deletingPathExtension
      let ext = (safe as NSString).pathExtension
      var file = dir.appendingPathComponent(safe)
      var n = 1
      while FileManager.default.fileExists(atPath: file.path) {
        file = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
        n += 1
      }
      try bytes.write(to: file, options: .atomic)
      result("Files (On My iPhone > Avora)")
    } catch {
      result(FlutterError(code: "failed", message: error.localizedDescription, details: nil))
    }
  }
}
