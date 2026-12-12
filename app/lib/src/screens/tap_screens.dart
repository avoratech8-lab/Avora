import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../money.dart';
import '../nfc.dart';
import '../pay_code.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';
import 'avora_pay_screens.dart';
import 'receive_sheet.dart';
import 'send_screen.dart';

/// Where a scanned or tapped pay code goes: to the Avora tag when there is
/// one (free and instant), otherwise to a bank transfer.
Widget payCodeScreen(PayCode code) => code.tag.isNotEmpty ? AvoraPayScreen(payCode: code) : SendScreen(payCode: code);

/// Opens the payment for a sticker tapped while Avora was closed or in the
/// background. Anything that isn't an Avora pay code is ignored.
void openTappedCode(BuildContext context, String text) {
  final code = PayCode.parse(text);
  if (code == null) return;
  HapticFeedback.mediumImpact();
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => payCodeScreen(code)));
}

bool get _iPhone => defaultTargetPlatform == TargetPlatform.iOS;

/// What to show when NFC is off or missing, shared by the tap screens.
class _NfcUnavailable extends StatelessWidget {
  const _NfcUnavailable({required this.status, required this.onRetry, this.fallback, this.receiving = false});

  final NfcStatus status;
  final VoidCallback onRetry;
  final Widget? fallback;

  /// On Tap to receive, where an iPhone with NFC still can't answer by tap.
  final bool receiving;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final off = status == NfcStatus.off;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Icon(off ? Icons.nfc_rounded : Icons.phonelink_erase_rounded, size: 56, color: theme.colorScheme.primary),
        const SizedBox(height: 16),
        Text(
          off
              ? 'Turn on NFC'
              : receiving && _iPhone
              ? "iPhones can't be tapped to pay"
              : "This phone can't tap to pay",
          key: const Key('nfc-unavailable'),
          textAlign: TextAlign.center,
          style: theme.textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        Text(
          off
              ? 'NFC is switched off. Turn it on in your phone settings, then come back.'
              : receiving && _iPhone
              ? 'Apple only lets an iPhone tap to pay, not be tapped. Show them your QR code, or tap their phone or sticker instead.'
              : "It doesn't have NFC, or it can't share by tap yet. A QR code works just as well.",
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 24),
        if (off) ...[
          PrimaryButton(
            key: const Key('nfc-settings'),
            label: 'Open NFC settings',
            onPressed: () => AppScope.of(context).nfc.openSettings(),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: onRetry, child: const Text("I've turned it on")),
        ],
        ?fallback,
      ],
    );
  }
}

/// A pulsing contactless mark: "hold it here".
class _TapPulse extends StatefulWidget {
  const _TapPulse({this.icon = Icons.contactless_rounded});

  final IconData icon;

  @override
  State<_TapPulse> createState() => _TapPulseState();
}

class _TapPulseState extends State<_TapPulse> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 200,
      height: 200,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, child) => Stack(
          alignment: Alignment.center,
          children: [
            for (final shift in const [0.0, 0.5])
              Opacity(
                opacity: (1 - ((_c.value + shift) % 1)).clamp(0.0, 1.0) * 0.5,
                child: Container(
                  width: 90 + 110 * ((_c.value + shift) % 1),
                  height: 90 + 110 * ((_c.value + shift) % 1),
                  decoration: const BoxDecoration(shape: BoxShape.circle, color: Brand.sky),
                ),
              ),
            child!,
          ],
        ),
        child: Container(
          width: 96,
          height: 96,
          decoration: const BoxDecoration(shape: BoxShape.circle, color: Brand.blue),
          child: Icon(widget.icon, size: 52, color: Colors.white),
        ),
      ),
    );
  }
}

/// Mixin for the tap screens: check NFC when opened and again on coming
/// back from settings.
mixin _NfcStatusCheck<T extends StatefulWidget> on State<T>, WidgetsBindingObserver {
  NfcStatus? status;
  late Nfc nfc;

  /// Runs once NFC is ready.
  void onReady();

  Future<void> checkNfc() async {
    final s = await nfc.status();
    if (!mounted) return;
    final was = status;
    setState(() => status = s);
    if (s == NfcStatus.ready && was != NfcStatus.ready) onReady();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) checkNfc();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    nfc = AppScope.of(context).nfc;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && status != NfcStatus.ready) checkNfc();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// Pay by holding the phone to an Avora sticker or to a friend's phone.
class TapToPayScreen extends StatefulWidget {
  const TapToPayScreen({super.key});

  @override
  State<TapToPayScreen> createState() => _TapToPayScreenState();
}

class _TapToPayScreenState extends State<TapToPayScreen> with WidgetsBindingObserver, _NfcStatusCheck {
  String? _hint;
  bool _done = false;
  bool _listening = false;

  @override
  void onReady() => _listen();

  Future<void> _listen() async {
    if (_listening) return;
    setState(() => _listening = true);
    while (mounted && !_done) {
      final text = await nfc.read();
      if (!mounted) return;
      if (text == null) {
        // The iPhone scan sheet was closed or timed out: offer to start again.
        setState(() => _listening = false);
        return;
      }
      final code = PayCode.parse(text);
      if (code == null) {
        HapticFeedback.heavyImpact();
        setState(() => _hint = "That isn't an Avora payment sticker. Try another, or scan a QR code.");
        continue;
      }
      _done = true;
      HapticFeedback.mediumImpact();
      Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => payCodeScreen(code)));
    }
  }

  @override
  void dispose() {
    nfc.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = status;
    final scan = TextButton.icon(
      key: const Key('tap-scan-instead'),
      onPressed: () =>
          Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => const ScanScreen())),
      icon: const Icon(Icons.qr_code_scanner_rounded),
      label: const Text('Scan a QR code instead'),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Tap to pay')),
      body: SafeArea(
        child: switch (s) {
          null => const Center(child: CircularProgressIndicator()),
          NfcStatus.ready => ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Center(child: _TapPulse()),
              const SizedBox(height: 16),
              Text(
                _iPhone
                    ? 'Hold the top of your iPhone to an Avora sticker or to their phone'
                    : 'Hold the back of your phone to an Avora sticker or to their phone',
                key: const Key('tap-to-pay-prompt'),
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                _hint ?? "We'll fill in who to pay. You'll see their name and approve with your PIN, as always.",
                key: const Key('tap-hint'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: _hint == null ? theme.colorScheme.onSurfaceVariant : Brand.danger,
                ),
              ),
              const SizedBox(height: 24),
              if (!_listening) ...[
                PrimaryButton(key: const Key('tap-again'), label: 'Ready to tap', onPressed: _listen),
                const SizedBox(height: 8),
              ],
              scan,
            ],
          ),
          _ => _NfcUnavailable(status: s, onRetry: checkNfc, fallback: scan),
        },
      ),
    );
  }
}

/// Be paid by holding phones together: this phone answers the payer's with
/// its pay code, for as long as the screen is open.
class TapToReceiveScreen extends StatefulWidget {
  const TapToReceiveScreen({super.key, required this.code});

  final PayCode code;

  @override
  State<TapToReceiveScreen> createState() => _TapToReceiveScreenState();
}

class _TapToReceiveScreenState extends State<TapToReceiveScreen> with WidgetsBindingObserver, _NfcStatusCheck {
  bool? _sharing;

  @override
  void onReady() => _share();

  Future<void> _share() async {
    final ok = await nfc.share(widget.code.encode());
    if (!mounted) {
      if (ok) nfc.stopSharing();
      return;
    }
    setState(() => _sharing = ok);
  }

  @override
  void dispose() {
    // Only while this screen is open: a phone in a pocket never gives out
    // its account.
    nfc.stopSharing();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final code = widget.code;
    final qr = Column(
      children: [
        const SizedBox(height: 8),
        Text('Let them scan instead', textAlign: TextAlign.center, style: theme.textTheme.titleSmall),
        const SizedBox(height: 12),
        Center(child: PayQr(code: code, size: 180)),
      ],
    );
    final s = status;
    Widget body;
    if (s == null || (s == NfcStatus.ready && _sharing == null)) {
      body = const Center(child: CircularProgressIndicator());
    } else if (s != NfcStatus.ready || _sharing == false) {
      body = _NfcUnavailable(
        status: s == NfcStatus.off ? s : NfcStatus.unsupported,
        onRetry: checkNfc,
        fallback: qr,
        receiving: true,
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const Center(child: _TapPulse()),
          const SizedBox(height: 16),
          Text(
            code.amount > 0 ? 'Ready to receive ${formatNaira(code.amount)}' : 'Ready to receive',
            key: const Key('tap-receive-title'),
            textAlign: TextAlign.center,
            style: theme.textTheme.titleLarge,
          ),
          if (code.note.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('for ${code.note}', textAlign: TextAlign.center, style: theme.textTheme.bodyLarge),
          ],
          const SizedBox(height: 12),
          Text(
            'Ask them to open Avora, choose Tap to pay, and hold their phone back to back with yours. '
            'Keep this screen open and your phone unlocked.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          Text(
            code.tag.isNotEmpty
                ? 'They pay @${code.tag}: free and instant.'
                : 'They pay account ${code.accountNumber}.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          ExpansionTile(title: const Text('Not working?'), children: [qr]),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Tap to receive')),
      body: SafeArea(child: body),
    );
  }
}

/// Write your pay code onto a blank NFC sticker for a shop counter, stall or
/// taxi: customers tap it with Avora to pay you.
class TapStickerScreen extends StatefulWidget {
  const TapStickerScreen({super.key, required this.code});

  /// The account (and tag) the sticker pays.
  final PayCode code;

  @override
  State<TapStickerScreen> createState() => _TapStickerScreenState();
}

enum _StickerStep { form, writing, done }

class _TapStickerScreenState extends State<TapStickerScreen> with WidgetsBindingObserver, _NfcStatusCheck {
  final _name = TextEditingController();
  bool _lock = true;
  _StickerStep _step = _StickerStep.form;

  @override
  void onReady() {}

  PayCode get _code => PayCode(
    bankCode: widget.code.bankCode,
    accountNumber: widget.code.accountNumber,
    tag: widget.code.tag,
    note: _name.text.trim(),
  );

  Future<void> _write() async {
    setState(() => _step = _StickerStep.writing);
    try {
      await nfc.write(_code.encode(), lock: _lock);
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() => _step = _StickerStep.done);
    } on NfcCancelled {
      if (mounted) setState(() => _step = _StickerStep.form);
    } on NfcException catch (e) {
      if (!mounted) return;
      setState(() => _step = _StickerStep.form);
      showMessage(context, e.message);
    }
  }

  Future<void> _stop() async {
    await nfc.cancel();
    if (mounted) setState(() => _step = _StickerStep.form);
  }

  @override
  void dispose() {
    if (_step == _StickerStep.writing) nfc.cancel();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = status;
    final muted = theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    Widget body;
    if (s == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (s != NfcStatus.ready) {
      body = _NfcUnavailable(status: s, onRetry: checkNfc);
    } else {
      body = switch (_step) {
        _StickerStep.form => ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          children: [
            Text(
              'Put a tap-to-pay sticker on your counter, stall or car. Customers hold their phone to it with '
              'Avora open and pay you in seconds.',
              style: muted,
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('sticker-name'),
              controller: _name,
              maxLength: 24,
              decoration: const InputDecoration(labelText: 'Shop or stall name (optional)', counterText: ''),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('sticker-lock'),
              contentPadding: EdgeInsets.zero,
              value: _lock,
              onChanged: (v) => setState(() => _lock = v),
              title: const Text('Lock the sticker'),
              subtitle: const Text(
                "Recommended. Nobody can change it to their own account, but you can't reuse it either.",
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'You need a blank NFC sticker (NTAG213, 215 or 216). They cost a few hundred naira.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            PrimaryButton(key: const Key('sticker-write'), label: 'Write sticker', onPressed: _write),
          ],
        ),
        _StickerStep.writing => ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Center(child: _TapPulse(icon: Icons.nfc_rounded)),
            const SizedBox(height: 16),
            Text(
              _iPhone ? 'Hold the sticker to the top of your iPhone' : 'Hold the sticker to the back of your phone',
              key: const Key('sticker-hold'),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text('Keep it still until your phone buzzes.', textAlign: TextAlign.center, style: muted),
            const SizedBox(height: 24),
            TextButton(onPressed: _stop, child: const Text('Cancel')),
          ],
        ),
        _StickerStep.done => ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Icon(Icons.check_circle_rounded, size: 72, color: Brand.blue),
            const SizedBox(height: 16),
            Text(
              'Sticker ready',
              key: const Key('sticker-done'),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              'Customers tap it with Avora to pay '
              '${widget.code.tag.isNotEmpty ? '@${widget.code.tag}' : 'account ${widget.code.accountNumber}'}.'
              '${_lock ? ' It is locked, so nobody can change it.' : ''}',
              textAlign: TextAlign.center,
              style: muted,
            ),
            const SizedBox(height: 24),
            PrimaryButton(label: 'Done', onPressed: () => Navigator.pop(context)),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('sticker-another'),
              onPressed: () => setState(() => _step = _StickerStep.form),
              child: const Text('Write another'),
            ),
          ],
        ),
      };
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Tap-to-pay sticker')),
      body: SafeArea(child: body),
    );
  }
}
