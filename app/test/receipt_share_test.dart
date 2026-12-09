import 'dart:convert';
import 'dart:io';

import 'package:avora/src/api/models.dart';
import 'package:avora/src/ui/receipt_share.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeSaver implements FileSaver {
  final saved = <(String, String, int)>[];

  @override
  Future<String> save(Uint8List bytes, String name, String mimeType) async {
    saved.add((name, mimeType, bytes.length));
    return 'Downloads';
  }
}

const _data = ReceiptDocumentData(
  heading: 'Transfer to ADA OBI',
  status: 'Delivered',
  amount: '₦5,000.00',
  reference: 'tr_1',
  rows: [('To', 'ADA OBI'), ('Reference', 'tr_1')],
);

/// Takes the message down at once, so no snack bar timer outlives the test.
void clearSnackBar(WidgetTester tester) =>
    tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).removeCurrentSnackBar();

/// Taps a button whose work needs real async (image capture, files), then settles.
Future<void> tapAndWait(WidgetTester tester, String key) async {
  await tester.runAsync(() async {
    await tester.tap(find.byKey(Key(key)));
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      tester.binding.scheduleFrame();
      await tester.pump();
    }
  });
  await tester.pumpAndSettle();
}

void main() {
  test('document rows are renamed, gain amount, status and the customer, and follow bank order', () {
    const d = ReceiptDocumentData(
      heading: 'Transfer to ADA OBI',
      status: 'Delivered',
      amount: '₦650,000.00',
      reference: 'tr_1',
      selfLabel: 'Sender',
      rows: [
        ('To', 'ADA OBI'),
        ('Account', '0123456781 · GTBank'),
        ('Note', 'Rent'),
        ('Fee', 'Free'),
        ('Date', '9 Dec 2026, 11:42:51'),
        ('Session ID', '000026'),
        ('Reference', 'tr_1'),
      ],
    );
    final rows = documentRows(d, self: 'ENCY LTD\n001****514');
    expect(
      [for (final (l, _) in rows) l],
      ['Reference', 'Session ID', 'Date', 'Amount', 'Status', 'Sender', 'Beneficiary', 'Account', 'Narration', 'Fee'],
    );
    // No profile yet: no sender row.
    expect(documentRows(d).any((r) => r.$1 == 'Sender'), isFalse);
  });

  test('the customer line masks the middle of the account number', () {
    final p = Profile(name: 'Ency Ltd', tag: '', phone: '', accountNumber: '0012345514');
    expect(selfLine(p), 'ENCY LTD\n001****514');
  });

  test('imagePdf writes a valid one-page PDF with the pixels on white', () {
    // 2x1: a red pixel and a fully transparent one.
    final rgba = Uint8List.fromList([255, 0, 0, 255, 0, 0, 0, 0]);
    final pdf = imagePdf(rgba, 2, 1, title: 'Avora receipt');
    final text = latin1.decode(pdf);
    expect(text, startsWith('%PDF-1.4'));
    expect(text.trimRight(), endsWith('%%EOF'));
    expect(text, contains('/Width 2 /Height 1'));
    expect(text, contains('/Title (Avora receipt)'));

    // Every xref offset points at its object.
    final xref = int.parse(RegExp(r'startxref\n(\d+)').firstMatch(text)!.group(1)!);
    expect(text.substring(xref, xref + 4), 'xref');
    final offsets = RegExp(r'(\d{10}) 00000 n').allMatches(text).map((m) => int.parse(m.group(1)!)).toList();
    expect(offsets, hasLength(6));
    for (var i = 0; i < offsets.length; i++) {
      expect(text.substring(offsets[i]), startsWith('${i + 1} 0 obj'));
    }

    // The image stream inflates to RGB, with transparency turned white.
    final start = text.indexOf('stream\n', text.indexOf('/Subtype /Image')) + 7;
    final end = text.indexOf('\nendstream', start);
    expect(ZLibCodec().decode(pdf.sublist(start, end)), [255, 0, 0, 255, 255, 255]);
  });

  group('share screen', () {
    late List<MethodCall> shared;
    late Directory tmp;

    setUp(() {
      shared = [];
      tmp = Directory.systemTemp.createTempSync('receipt');
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/share'), (c) async {
        shared.add(c);
        return '';
      });
      m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (c) async => tmp.path);
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    for (final (key, ext, mime) in [('share-image', 'png', 'image/png'), ('share-pdf', 'pdf', 'application/pdf')]) {
      testWidgets('$key shares a named .$ext file', (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ReceiptShareScreen(data: _data, text: 't'),
          ),
        );
        await tester.pumpAndSettle();
        await tapAndWait(tester, key);
        expect(find.textContaining("couldn't"), findsNothing);
        final args = shared.single.arguments as Map;
        final path = (args['paths'] as List).single as String;
        expect(path, endsWith('/avora-receipt-tr_1.$ext'));
        expect(File(path).lengthSync(), greaterThan(1000));
        expect(args['mimeTypes'], [mime]);
      });
    }

    testWidgets('Save image and Save PDF hand the files to the saver', (tester) async {
      final saver = FakeSaver();
      await tester.pumpWidget(
        MaterialApp(
          home: ReceiptShareScreen(data: _data, text: 't', saver: saver),
        ),
      );
      await tester.pumpAndSettle();
      await tapAndWait(tester, 'download-image');
      expect(find.text('Saved to Downloads'), findsOneWidget);
      clearSnackBar(tester);
      await tapAndWait(tester, 'download-pdf');
      clearSnackBar(tester);
      expect(
        [for (final (n, m, _) in saver.saved) (n, m)],
        [('avora-receipt-tr_1.png', 'image/png'), ('avora-receipt-tr_1.pdf', 'application/pdf')],
      );
    });
  });
}
