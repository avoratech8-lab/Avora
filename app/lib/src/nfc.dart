import 'dart:async';

import 'package:flutter/services.dart';

/// Whether this phone can tap to pay.
enum NfcStatus {
  /// No NFC chip (an iPad, a very old phone).
  unsupported,

  /// The chip is there but switched off in settings (Android only).
  off,
  ready,
}

/// Why a sticker couldn't be written, in words for the customer.
class NfcException implements Exception {
  const NfcException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The customer closed the iPhone's scan sheet before a sticker was written.
class NfcCancelled extends NfcException {
  const NfcCancelled() : super('');
}

/// Tap to pay over NFC. Every tap carries an Avora pay code (the same text
/// as the QR code), so a tap only ever fills in who to pay: the payer still
/// sees the checked name and approves with their PIN.
///
/// - [read]: hold the phone to an Avora sticker or to a phone sharing its code.
/// - [write]: put your pay code on a blank NFC sticker, for a shop counter.
/// - [share]: let a payer's phone read your code from yours (Android only:
///   iPhones need an Apple entitlement for card emulation).
/// - [launches]: a sticker tapped while Avora was in the background or closed,
///   or on iPhone an `avora:pay` link opened from the Camera app.
///
/// On iPhone, [read] and [write] show iOS's own scan sheet, which the
/// customer can close: then [read] returns null and [write] throws
/// [NfcCancelled]. A sheet also closes by itself after a minute.
abstract class Nfc {
  Future<NfcStatus> status();

  /// Waits for one tap and returns what the tag or phone held, or null if
  /// [cancel] was called first or the iPhone scan sheet was closed.
  Future<String?> read();

  /// Waits for a sticker and writes [text] to it. With [lock], the sticker
  /// can never be changed again, so nobody can swap in their own account.
  Future<void> write(String text, {bool lock = false});

  /// Stops a [read] or [write] that is waiting for a tap.
  Future<void> cancel();

  /// Answers payers' phones with [text] until [stopSharing]. False when this
  /// phone can't (no card emulation, or an iPhone).
  Future<bool> share(String text);
  Future<void> stopSharing();

  /// The pay code from the sticker that opened the app, once.
  Future<String?> takeLaunch();

  /// Stickers tapped while the app is running but not reading.
  Stream<String> get launches;

  /// Opens the phone's NFC settings.
  Future<void> openSettings();
}

/// The real chip, through `MainActivity.kt` on Android and
/// `AvoraNfcPlugin.swift` (Core NFC) on iPhone. Anywhere the channel isn't
/// there (tests) it reports [NfcStatus.unsupported].
class PlatformNfc implements Nfc {
  PlatformNfc() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'launch' && call.arguments is String) _launches.add(call.arguments as String);
    });
  }

  static const _channel = MethodChannel('avora/nfc');
  final _launches = StreamController<String>.broadcast();

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<NfcStatus> status() async {
    final s = await _call<String>('status');
    return switch (s) {
      'ready' => NfcStatus.ready,
      'off' => NfcStatus.off,
      _ => NfcStatus.unsupported,
    };
  }

  @override
  Future<String?> read() => _call<String>('read');

  @override
  Future<void> write(String text, {bool lock = false}) async {
    try {
      await _channel.invokeMethod<void>('write', {'text': text, 'lock': lock});
    } on PlatformException catch (e) {
      if (e.code == 'cancelled') throw const NfcCancelled();
      throw NfcException(e.message ?? "We couldn't write to that sticker. Hold it still and try again.");
    } on MissingPluginException {
      throw const NfcException("This phone can't write NFC stickers.");
    }
  }

  @override
  Future<void> cancel() => _call<void>('cancel');

  @override
  Future<bool> share(String text) async => await _call<bool>('share', text) ?? false;

  @override
  Future<void> stopSharing() => _call<void>('stopSharing');

  @override
  Future<String?> takeLaunch() => _call<String>('takeLaunch');

  @override
  Stream<String> get launches => _launches.stream;

  @override
  Future<void> openSettings() => _call<void>('openSettings');
}

/// For tests and screenshots: a phone with NFC where taps are made by hand.
class FakeNfc implements Nfc {
  FakeNfc({this.current = NfcStatus.ready, this.canShare = true});

  NfcStatus current;
  bool canShare;

  /// What was last written, and whether it was locked.
  String? written;
  bool lockedSticker = false;

  /// What is being shared right now, if anything.
  String? sharing;

  /// Set to make the next write fail with this message.
  String? writeError;

  String? launch;
  final _launches = StreamController<String>.broadcast();
  Completer<String?>? _reading;
  Completer<void>? _writing;
  ({String text, bool lock})? _pending;

  bool get waiting => _reading != null || _writing != null;

  /// The customer closes the iPhone's scan sheet, or it times out.
  void closeSheet() {
    _reading?.complete(null);
    _reading = null;
    _writing?.completeError(const NfcCancelled());
    _writing = null;
    _pending = null;
  }

  /// A tag or phone holding [text] touches this one.
  void tap(String text) {
    final r = _reading;
    if (r != null) {
      _reading = null;
      r.complete(text);
      return;
    }
    final w = _writing;
    final p = _pending;
    if (w != null && p != null) {
      _writing = null;
      _pending = null;
      if (writeError != null) {
        w.completeError(NfcException(writeError!));
        return;
      }
      written = p.text;
      lockedSticker = p.lock;
      w.complete();
      return;
    }
    _launches.add(text);
  }

  @override
  Future<NfcStatus> status() async => current;

  @override
  Future<String?> read() {
    _reading = Completer<String?>();
    return _reading!.future;
  }

  @override
  Future<void> write(String text, {bool lock = false}) {
    _pending = (text: text, lock: lock);
    _writing = Completer<void>();
    return _writing!.future;
  }

  @override
  Future<void> cancel() async {
    _reading?.complete(null);
    _reading = null;
    _writing?.complete();
    _writing = null;
    _pending = null;
  }

  @override
  Future<bool> share(String text) async {
    if (!canShare) return false;
    sharing = text;
    return true;
  }

  @override
  Future<void> stopSharing() async => sharing = null;

  @override
  Future<String?> takeLaunch() async {
    final l = launch;
    launch = null;
    return l;
  }

  @override
  Stream<String> get launches => _launches.stream;

  @override
  Future<void> openSettings() async {}
}
