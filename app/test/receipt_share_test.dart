import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:avora/src/api/models.dart';
import 'package:avora/src/ui/receipt_share.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
