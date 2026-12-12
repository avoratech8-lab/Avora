import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../api/models.dart';
import '../app.dart';
import 'theme.dart';

/// Everything a branded receipt needs, whatever kind of payment it is.
class ReceiptDocumentData {
  const ReceiptDocumentData({
    required this.heading,
    required this.status,
    required this.amount,
    required this.rows,
    required this.reference,
    this.selfLabel,
  });

  /// "Transfer to ADA OBI", "MTN Airtime".
  final String heading;

  /// "Delivered", "Successful", "Didn't go through".
  final String status;
  final String amount;
  final List<(String, String)> rows;

  /// Used in the file name.
  final String reference;

  /// The customer's own row, such as "Sender", filled in from their profile; null leaves it out.
  final String? selfLabel;
}

/// The labels the receipt screen uses, renamed to what banks print on a receipt.
const _documentLabels = {'To': 'Beneficiary', 'From': 'Sender', 'Note': 'Narration'};

/// The order rows go in on the document; anything not named here follows.
const _documentOrder = [
  'Reference',
  'Session ID',
  'Date',
  'Amount',
  'Status',
  'Sender',
  'Beneficiary',
  'Account',
  'Tag',
  'Service',
  'Provider',
  'Plan',
  'Number',
  'Name',
];

/// The rows printed on the document: renamed, with amount, status and the customer added, then ordered.
List<(String, String)> documentRows(ReceiptDocumentData d, {String? self}) {
  final rows = <(String, String)>[
    ('Amount', d.amount),
    ('Status', d.status),
    if (d.selfLabel != null && self != null && self.isNotEmpty) (d.selfLabel!, self),
    for (final (l, v) in d.rows) (_documentLabels[l] ?? l, v),
  ];
  int rank((String, String) r) {
    final i = _documentOrder.indexOf(r.$1);
    return i < 0 ? _documentOrder.length : i;
  }

  // List.sort isn't stable, so break ties by the original position.
  final indexed = [for (var i = 0; i < rows.length; i++) (i, rows[i])];
  indexed.sort((a, b) {
    final c = rank(a.$2).compareTo(rank(b.$2));
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  return [for (final (_, r) in indexed) r];
}

/// "ADA OBI" and "001*****514": the customer's name and masked account number.
String selfLine(Profile p) {
  final a = p.accountNumber;
  final masked = a.length >= 6 ? '${a.substring(0, 3)}${'*' * (a.length - 6)}${a.substring(a.length - 3)}' : a;
  return [p.name.toUpperCase(), masked].where((s) => s.isNotEmpty).join('\n');
}

const receiptDisclaimer =
    'This receipt shows a transaction made on Avora. A transfer marked delivered has been sent to the '
    "recipient's bank; if they say it hasn't arrived, their bank can trace it with the session ID. Because "
    'banks and networks can be slow, a credit may take time to show. A transfer that does not go through is '
    'refunded to your Avora wallet automatically. All transactions are subject to verification and our '
    'security checks.';

/// The receipt as a page: Avora logo, title, labelled rows and a disclaimer.
///
/// Always drawn light and at a fixed width, so the image and PDF look the
/// same whatever the phone's theme or text size.
class BrandedReceipt extends StatelessWidget {
  const BrandedReceipt({super.key, required this.data, this.self});

  static const width = 400.0;

  final ReceiptDocumentData data;
  final String? self;

  @override
  Widget build(BuildContext context) {
    final theme = buildTheme(Brightness.light);
    final t = theme.textTheme;
    final rows = documentRows(data, self: self);
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
      child: Theme(
        data: theme,
        child: Material(
          color: Colors.white,
          child: SizedBox(
            width: width,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(height: 6, decoration: const BoxDecoration(gradient: Brand.cardGradient)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 22, 24, 0),
                  child: Row(
                    children: [
                      Image.asset('assets/brand/avora-logo.png', height: 46, key: const Key('receipt-logo')),
                      const Spacer(),
                      _StatusPill(status: data.status),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  'Transaction Receipt',
                  textAlign: TextAlign.center,
                  style: t.titleLarge?.copyWith(color: Brand.navy),
                ),
                const SizedBox(height: 4),
                Text(
                  data.heading,
                  textAlign: TextAlign.center,
                  style: t.bodyMedium?.copyWith(color: const Color(0xFF5B6478)),
                ),
                const SizedBox(height: 18),
                Container(
                  color: const Color(0xFFF4F6FA),
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
                  child: Stack(
                    children: [
                      // A faint "A" behind the rows, like the watermark on a bank slip.
                      Positioned.fill(
                        child: Center(
                          child: Opacity(opacity: 0.05, child: Image.asset('assets/brand/avora-mark.png', width: 280)),
                        ),
                      ),
                      Column(
                        children: [for (final (l, v) in rows) _DocRow(label: l, value: v, strong: l == 'Amount')],
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 20, 28, 6),
                  child: Column(
                    children: [
                      Text(
                        'DISCLAIMER',
                        style: t.labelSmall?.copyWith(color: Brand.navy, letterSpacing: 1.2, fontSize: 10),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        receiptDisclaimer,
                        textAlign: TextAlign.center,
                        style: t.bodySmall?.copyWith(fontSize: 9.5, height: 1.5, color: const Color(0xFF5B6478)),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 10, 24, 18),
                  child: Text(
                    'Thank you for banking with Avora. Bank Smarter. Live Better.',
                    textAlign: TextAlign.center,
                    style: t.labelSmall?.copyWith(color: Brand.blue, fontSize: 10),
                  ),
                ),
                Container(height: 6, color: Brand.orange),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status});

  final String status;

  @override
  Widget build(BuildContext context) {
    final good = const {'Delivered', 'Successful', 'Sent', 'Received'}.contains(status);
    final color = good ? const Color(0xFF14804A) : Brand.warning;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
      child: Text(status, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color, fontSize: 11.5)),
    );
  }
}

class _DocRow extends StatelessWidget {
  const _DocRow({required this.label, required this.value, this.strong = false});

  final String label;
  final String value;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE3E8F0)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 118,
            child: Text('$label:', style: t.labelMedium?.copyWith(color: Brand.blue, fontSize: 11.5)),
          ),
          Expanded(
            child: Text(
              value,
              style: (strong ? t.titleMedium : t.bodySmall)?.copyWith(
                color: Brand.navy,
                fontSize: strong ? 15 : 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shows the branded receipt and shares it as an image, a PDF or text.
class ReceiptShareScreen extends StatefulWidget {
  const ReceiptShareScreen({super.key, required this.data, required this.text, this.saver = const DeviceFileSaver()});

  final ReceiptDocumentData data;

  /// Where Download puts the file; tests swap it out.
  final FileSaver saver;

  /// The plain-text version, still offered for chats that want words.
  final String text;

  @override
  State<ReceiptShareScreen> createState() => _ReceiptShareScreenState();
}

class _ReceiptShareScreenState extends State<ReceiptShareScreen> {
  final _boundary = GlobalKey();
  String? _self;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.data.selfLabel != null && _self == null) {
      AppScope.of(context).api.profile().then((p) {
        if (mounted) setState(() => _self = selfLine(p));
      }, onError: (_) {});
    }
  }

  String get _fileBase {
    final ref = widget.data.reference.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
    return ref.isEmpty ? 'avora-receipt' : 'avora-receipt-$ref';
  }

  Future<ui.Image> _capture() async {
    final box = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    return box.toImage(pixelRatio: 3);
  }

  /// Draws the receipt as a PNG or a PDF: (bytes, file name, MIME type).
  Future<(Uint8List, String, String)> _make(String kind) async {
    // Let any rebuild from pressing the button paint first; toImage needs a painted boundary.
    await WidgetsBinding.instance.endOfFrame;
    final image = await _capture();
    try {
      if (kind == 'image') {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        return (png!.buffer.asUint8List(), '$_fileBase.png', 'image/png');
      }
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final pdf = imagePdf(rgba!.buffer.asUint8List(), image.width, image.height, title: 'Avora receipt');
      return (pdf, '$_fileBase.pdf', 'application/pdf');
    } finally {
      image.dispose();
    }
  }

  Future<void> _run(Future<void> Function() job, String failed) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await job();
    } catch (_) {
      if (mounted) showMessage(context, failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _share(String kind) => _run(() async {
    if (kind == 'text') {
      await SharePlus.instance.share(ShareParams(text: widget.text, subject: 'Avora receipt'));
      return;
    }
    final (bytes, name, mime) = await _make(kind);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile.fromData(bytes, mimeType: mime)],
        // XFile.fromData drops its name on phones, so name the file here.
        fileNameOverrides: [name],
        subject: 'Avora receipt',
        title: widget.data.heading,
      ),
    );
  }, "We couldn't make the receipt. Try again, or share it as text.");

  Future<void> _download(String kind) => _run(() async {
    final (bytes, name, mime) = await _make(kind);
    final where = await widget.saver.save(bytes, name, mime);
    if (mounted) showMessage(context, 'Saved to $where');
  }, "We couldn't save the receipt. Try again, or share it instead.");

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Share receipt')),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(4),
                        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 16)],
                      ),
                      child: RepaintBoundary(
                        key: _boundary,
                        child: BrandedReceipt(key: const Key('receipt-document'), data: widget.data, self: _self),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('share-image'),
                      onPressed: _busy ? null : () => _share('image'),
                      icon: const Icon(Icons.image_outlined),
                      label: const Text('Share image'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const Key('share-pdf'),
                      onPressed: _busy ? null : () => _share('pdf'),
                      icon: const Icon(Icons.picture_as_pdf_outlined),
                      label: const Text('Share PDF'),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('download-image'),
                      onPressed: _busy ? null : () => _download('image'),
                      icon: const Icon(Icons.download_rounded),
                      label: const Text('Save image'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('download-pdf'),
                      onPressed: _busy ? null : () => _download('pdf'),
                      icon: const Icon(Icons.download_rounded),
                      label: const Text('Save PDF'),
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              key: const Key('share-text'),
              onPressed: _busy ? null : () => _share('text'),
              child: Text('Share as text instead', style: TextStyle(color: theme.colorScheme.onSurfaceVariant)),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

/// Saves a file where the customer can find it again.
abstract interface class FileSaver {
  /// Saves [bytes] as [name] and says where it went, such as "Gallery (Pictures/Avora)".
  Future<String> save(Uint8List bytes, String name, String mimeType);
}

/// Android: images go to Pictures/Avora so they show in the gallery, other files to Downloads.
/// iPhone: images go to Photos, other files to Files (On My iPhone > Avora).
class DeviceFileSaver implements FileSaver {
  const DeviceFileSaver();

  static const _channel = MethodChannel('avora/downloads');

  @override
  Future<String> save(Uint8List bytes, String name, String mimeType) async {
    final where = await _channel.invokeMethod<String>('save', {'bytes': bytes, 'name': name, 'mime': mimeType});
    return where ?? 'your phone';
  }
}

/// A one-page PDF holding an image, drawn on white and scaled to A4 width.
///
/// [rgba] is raw RGBA pixels, as `ImageByteFormat.rawRgba` gives them.
Uint8List imagePdf(Uint8List rgba, int width, int height, {String title = ''}) {
  // PDF images have no alpha here, so blend onto white.
  final rgb = Uint8List(width * height * 3);
  for (var i = 0, j = 0; i < rgba.length; i += 4, j += 3) {
    final a = rgba[i + 3];
    for (var c = 0; c < 3; c++) {
      rgb[j + c] = (rgba[i + c] * a + 255 * (255 - a)) ~/ 255;
    }
  }
  final pixels = ZLibCodec(level: 9).encode(rgb);

  const pageWidth = 595.0; // A4 width in points
  final pageHeight = pageWidth * height / width;
  String n(double v) => v.toStringAsFixed(2);

  final out = BytesBuilder(copy: false);
  final offsets = <int>[];
  void add(String s) => out.add(latin1.encode(s));
  void obj(String body, [List<int>? stream]) {
    offsets.add(out.length);
    add('${offsets.length} 0 obj\n$body');
    if (stream != null) {
      add('\nstream\n');
      out.add(stream);
      add('\nendstream');
    }
    add('\nendobj\n');
  }

  final draw = latin1.encode('q ${n(pageWidth)} 0 0 ${n(pageHeight)} 0 0 cm /Im0 Do Q');
  // Keep the title to plain characters so it needs no escaping.
  final safeTitle = title.replaceAll(RegExp(r'[^A-Za-z0-9 .,_-]'), '');

  add('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n');
  obj('<< /Type /Catalog /Pages 2 0 R >>');
  obj('<< /Type /Pages /Kids [3 0 R] /Count 1 >>');
  obj(
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${n(pageWidth)} ${n(pageHeight)}] '
    '/Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >>',
  );
  obj(
    '<< /Type /XObject /Subtype /Image /Width $width /Height $height /ColorSpace /DeviceRGB '
    '/BitsPerComponent 8 /Filter /FlateDecode /Length ${pixels.length} >>',
    pixels,
  );
  obj('<< /Length ${draw.length} >>', draw);
  obj('<< /Title ($safeTitle) /Producer (Avora) >>');

  final xref = out.length;
  add('xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n');
  for (final o in offsets) {
    add('${o.toString().padLeft(10, '0')} 00000 n \n');
  }
  add('trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R /Info ${offsets.length} 0 R >>\nstartxref\n$xref\n%%EOF\n');
  return out.takeBytes();
}
