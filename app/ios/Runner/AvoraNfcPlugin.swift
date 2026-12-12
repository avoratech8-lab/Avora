import CoreNFC
import Flutter
import UIKit

/// Tap to pay on iPhone: the "avora/nfc" channel (see lib/src/nfc.dart),
/// the iPhone half of what MainActivity.kt does on Android.
///
/// - read: holds a Core NFC session open until an Avora sticker, or an
///   Android phone sharing its pay code, touches the top of the iPhone.
/// - write: puts a pay code on a blank sticker, and can lock it for good.
/// - share: always false. Answering another phone like a sticker needs
///   Apple's NFC card emulation entitlement, which Apple grants only to some
///   apps in some countries, so iPhones show their QR code instead.
/// - launches: an `avora:pay?...` link opened from outside the app, such as
///   a QR code read by the iPhone's Camera app.
///
/// iOS shows its own "Ready to scan" sheet over the app while a session is
/// open; the customer can cancel it, which ends a read with nothing and a
/// write with "cancelled".
final class AvoraNfcPlugin: NSObject, FlutterPlugin, FlutterSceneLifeCycleDelegate, NFCNDEFReaderSessionDelegate {
  private var channel: FlutterMethodChannel?

  private var session: NFCNDEFReaderSession?
  private var pending: FlutterResult?
  private var writeText: String?
  private var writeLock = false

  /// A link that opened the app before Flutter asked for it.
  private var launch: String?

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = AvoraNfcPlugin()
    let channel = FlutterMethodChannel(name: "avora/nfc", binaryMessenger: registrar.messenger())
    instance.channel = channel
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addApplicationDelegate(instance)
    registrar.addSceneDelegate(instance)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "status":
      // iPhones have no NFC switch: it is there (iPhone 7 and later) or not.
      result(NFCNDEFReaderSession.readingAvailable ? "ready" : "unsupported")
    case "read":
      start(result: result, write: nil, lock: false)
    case "write":
      let args = call.arguments as? [String: Any]
      guard let text = args?["text"] as? String else {
        result(FlutterError(code: "bad_args", message: "text is needed", details: nil))
        return
      }
      start(result: result, write: text, lock: args?["lock"] as? Bool ?? false)
    case "cancel":
      stop()
      result(nil)
    case "share":
      result(false)
    case "stopSharing":
      result(nil)
    case "takeLaunch":
      result(launch)
      launch = nil
    case "openSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Sessions

  private func start(result: @escaping FlutterResult, write text: String?, lock: Bool) {
    stop()
    guard NFCNDEFReaderSession.readingAvailable else {
      if text == nil {
        result(nil)
      } else {
        result(FlutterError(code: "write", message: "This iPhone can't write NFC stickers.", details: nil))
      }
      return
    }
    pending = result
    writeText = text
    writeLock = lock
    let s = NFCNDEFReaderSession(delegate: self, queue: .main, invalidateAfterFirstRead: false)
    s.alertMessage = text == nil
      ? "Hold the top of your iPhone to an Avora sticker or to their phone."
      : "Hold the top of your iPhone to a blank NFC sticker. Keep it still until it's done."
    session = s
    s.begin()
  }

  /// Ends any waiting read or write as if nothing was tapped.
  private func stop() {
    let r = pending
    pending = nil
    writeText = nil
    r?(nil)
    session?.invalidate()
    session = nil
  }

  private func succeed(_ session: NFCNDEFReaderSession, _ value: String?, alert: String) {
    guard session === self.session else { return }
    let r = pending
    pending = nil
    writeText = nil
    self.session = nil
    session.alertMessage = alert
    session.invalidate()
    r?(value)
  }

  private func fail(_ session: NFCNDEFReaderSession, _ message: String) {
    guard session === self.session else { return }
    let r = pending
    pending = nil
    writeText = nil
    self.session = nil
    session.invalidate(errorMessage: message)
    r?(FlutterError(code: "write", message: message, details: nil))
  }

  /// Keeps the sheet open for another try, with [message] on it.
  private func retry(_ session: NFCNDEFReaderSession, _ message: String) {
    guard session === self.session else { return }
    session.alertMessage = message
    session.restartPolling()
  }

  // MARK: - NFCNDEFReaderSessionDelegate

  func readerSession(_ session: NFCNDEFReaderSession, didInvalidateWithError error: Error) {
    // Called after our own invalidate() too; by then the session is no longer ours.
    guard session === self.session else { return }
    self.session = nil
    let r = pending
    let writing = writeText != nil
    pending = nil
    writeText = nil
    guard let r = r else { return }
    let code = (error as? NFCReaderError)?.code
    if !writing {
      // Cancelled, timed out after a minute, or the app left the screen:
      // the tap screen offers to start again.
      r(nil)
    } else if code == .readerSessionInvalidationErrorUserCanceled {
      r(FlutterError(code: "cancelled", message: nil, details: nil))
    } else if code == .readerSessionInvalidationErrorSessionTimeout {
      r(FlutterError(code: "write", message: "No sticker was found. Try again and hold it to the top of your iPhone.", details: nil))
    } else {
      r(FlutterError(code: "write", message: "We couldn't write to that sticker. Hold it still and try again.", details: nil))
    }
  }

  func readerSession(_ session: NFCNDEFReaderSession, didDetectNDEFs messages: [NFCNDEFMessage]) {
    // Not called: readerSession(_:didDetect:) below handles every tag.
  }

  func readerSession(_ session: NFCNDEFReaderSession, didDetect tags: [NFCNDEFTag]) {
    guard session === self.session else { return }
    if tags.count > 1 {
      retry(session, "More than one sticker is near. Hold just one.")
      return
    }
    guard let tag = tags.first else { return }
    session.connect(to: tag) { error in
      if error != nil {
        self.retry(session, "Hold it still and try again.")
        return
      }
      if let text = self.writeText {
        self.write(text, lock: self.writeLock, to: tag, in: session)
      } else {
        self.read(tag, in: session)
      }
    }
  }

  // MARK: - Reading and writing

  private func read(_ tag: NFCNDEFTag, in session: NFCNDEFReaderSession) {
    tag.readNDEF { message, _ in
      guard let text = message.flatMap(Self.firstText), Self.looksLikePayCode(text) else {
        self.retry(session, "That isn't an Avora payment sticker. Try another, or scan a QR code.")
        return
      }
      self.succeed(session, text, alert: "Got it")
    }
  }

  private func write(_ text: String, lock: Bool, to tag: NFCNDEFTag, in session: NFCNDEFReaderSession) {
    tag.queryNDEFStatus { status, capacity, error in
      if error != nil {
        self.retry(session, "Hold it still and try again.")
        return
      }
      switch status {
      case .notSupported:
        self.fail(session, "That isn't a sticker we can write to. Use an NTAG213, 215 or 216.")
        return
      case .readOnly:
        self.fail(session, "This sticker is locked. Use a blank one.")
        return
      default:
        break
      }
      guard let uri = NFCNDEFPayload.wellKnownTypeURIPayload(string: text) else {
        self.fail(session, "We couldn't write to that sticker. Hold it still and try again.")
        return
      }
      // With the Android app record, an Android phone without Avora opens the
      // Play Store, as stickers written on Android do.
      let app = NFCNDEFPayload(
        format: .nfcExternal,
        type: Data("android.com:pkg".utf8),
        identifier: Data(),
        payload: Data("com.avora.avora".utf8)
      )
      let withApp = NFCNDEFMessage(records: [uri, app])
      let bare = NFCNDEFMessage(records: [uri])
      let message: NFCNDEFMessage
      if withApp.length <= capacity {
        message = withApp
      } else if bare.length <= capacity {
        message = bare
      } else {
        self.fail(session, "This sticker is too small. Use a shorter name, or an NTAG215 or NTAG216 sticker.")
        return
      }
      tag.writeNDEF(message) { error in
        if error != nil {
          self.fail(session, "We couldn't write to that sticker. Hold it still and try again.")
          return
        }
        guard lock else {
          self.succeed(session, nil, alert: "Sticker ready")
          return
        }
        tag.writeLock { error in
          if error != nil {
            self.fail(session, "We wrote the sticker but couldn't lock it. Try an NTAG213, 215 or 216 sticker.")
          } else {
            self.succeed(session, nil, alert: "Sticker ready and locked")
          }
        }
      }
    }
  }

  /// The first URI or text record: an Avora pay code is a URI record.
  private static func firstText(_ message: NFCNDEFMessage) -> String? {
    for record in message.records {
      if let url = record.wellKnownTypeURIPayload() { return url.absoluteString }
      let (text, _) = record.wellKnownTypeTextPayload()
      if let text = text { return text }
    }
    return nil
  }

  /// What PayCode.parse can read: an avora:pay link or a bare 10-digit account
  /// number. Anything else keeps the sheet open for another tap.
  private static func looksLikePayCode(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("avora:pay") { return true }
    return t.count == 10 && t.allSatisfy { $0.isASCII && $0.isNumber }
  }

  // MARK: - Links that open the app

  private func opened(_ url: URL) -> Bool {
    guard url.scheme == "avora" else { return false }
    let text = url.absoluteString
    // Home listens for these; before Flutter is running, it asks with takeLaunch.
    if let channel = channel {
      channel.invokeMethod("launch", arguments: text)
    } else {
      launch = text
    }
    return true
  }

  @objc(scene:willConnectToSession:options:)
  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions?) -> Bool {
    // A cold start: Home picks it up with takeLaunch.
    if let url = connectionOptions?.urlContexts.first?.url, url.scheme == "avora" {
      launch = url.absoluteString
    }
    return false
  }

  @objc(scene:openURLContexts:)
  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    guard let url = URLContexts.first?.url else { return false }
    return opened(url)
  }

  func application(_ application: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    opened(url)
  }
}
