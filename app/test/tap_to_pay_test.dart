import 'package:avora/src/api/demo_api.dart';
import 'package:avora/src/app.dart';
import 'package:avora/src/credentials.dart';
import 'package:avora/src/nfc.dart';
import 'package:avora/src/pay_code.dart';
import 'package:avora/src/recipients.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(AvoraApp, DemoAvoraApi, FakeNfc)> signedInApp({FakeNfc? nfc}) async {
  final store = MemoryKeyValueStore();
  final creds = await Credentials.load(store);
  final api = DemoAvoraApi(credentials: creds);
  final c = await api.startOtp('08031234567');
  await api.verify(challengeId: c, code: DemoAvoraApi.code, pin: '135790');
  final fake = nfc ?? FakeNfc();
  return (AvoraApp(api: api, credentials: creds, recipients: await RecentRecipients.load(store), nfc: fake), api, fake);
}

// The tap screens pulse forever, so pumpAndSettle would never finish there.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> openMore(WidgetTester tester, String item) async {
  await tester.tap(find.byKey(const Key('action-more')));
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(find.text(item), 100, scrollable: find.byType(Scrollable).last);
  await tester.tap(find.text(item));
  await settle(tester);
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first
      ..physicalSize = const Size(1170, 2532)
      ..devicePixelRatio = 3;
  });

  testWidgets('tap a sticker with a tag: pay the tag free, with the amount and note filled in', (tester) async {
    final (app, _, nfc) = await signedInApp();
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('tap')));
    await settle(tester);
    expect(find.byKey(const Key('tap-to-pay-prompt')), findsOneWidget);
    expect(nfc.waiting, isTrue);

    // Something that isn't ours: say so and keep listening.
    nfc.tap('https://example.com');
    await settle(tester);
    expect(find.textContaining("isn't an Avora payment sticker"), findsOneWidget);
    expect(nfc.waiting, isTrue);

    nfc.tap(
      const PayCode(bankCode: '302', accountNumber: '9012345678', tag: 'tolu', amount: 150000, note: 'Suya').encode(),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('Send to Avora'), findsOneWidget);
    expect(find.text('Tolu Adeyemi'), findsOneWidget);
    expect(nfc.waiting, isFalse);

    await tester.tap(find.byKey(const Key('avora-next')));
    await tester.pumpAndSettle();
    expect(find.textContaining('1,500'), findsWidgets);
    expect(find.text('Suya'), findsOneWidget);
  });

  testWidgets('tap a sticker without a tag: a bank transfer with the name checked', (tester) async {
    final (app, _, nfc) = await signedInApp();
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('tap')));
    await settle(tester);
    nfc.tap(const PayCode(bankCode: '058', accountNumber: '0123456781').encode());
    await tester.pumpAndSettle();
    expect(find.text('GTBank'), findsOneWidget);
    expect(find.text('DEMO USER 6781'), findsOneWidget);
  });

  testWidgets('NFC off asks to turn it on; no NFC offers the QR scanner', (tester) async {
    final nfc = FakeNfc(current: NfcStatus.off);
    final (app, _, _) = await signedInApp(nfc: nfc);
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('tap')));
    await tester.pumpAndSettle();
    expect(find.text('Turn on NFC'), findsOneWidget);
    expect(nfc.waiting, isFalse);

    nfc.current = NfcStatus.ready;
    await tester.tap(find.text("I've turned it on"));
    await settle(tester);
    expect(find.byKey(const Key('tap-to-pay-prompt')), findsOneWidget);
    expect(nfc.waiting, isTrue);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(nfc.waiting, isFalse);

    nfc.current = NfcStatus.unsupported;
    await tester.tap(find.byKey(const Key('tap')));
    await tester.pumpAndSettle();
    expect(find.text("This phone can't tap to pay"), findsOneWidget);
    expect(find.byKey(const Key('tap-scan-instead')), findsOneWidget);
  });

  testWidgets('tap to receive shares the request only while the screen is open', (tester) async {
    final (app, _, nfc) = await signedInApp();
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add money'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('request-money')));
    await tester.tap(find.byKey(const Key('request-money')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('request-amount')), '2,000');
    await tester.enterText(find.byKey(const Key('request-note')), 'fuel');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('request-tap')));
    await tester.tap(find.byKey(const Key('request-tap')));
    await settle(tester);

    expect(find.text('Ready to receive ₦2,000.00'), findsOneWidget);
    final shared = PayCode.parse(nfc.sharing!)!;
    expect(shared.amount, 200000);
    expect(shared.note, 'fuel');

    await tester.pageBack();
    await settle(tester);
    expect(nfc.sharing, isNull);
  });

  testWidgets("a phone that can't share by tap shows the QR code instead", (tester) async {
    final (app, _, nfc) = await signedInApp(nfc: FakeNfc(canShare: false));
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add money'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('tap-to-receive')));
    await tester.tap(find.byKey(const Key('tap-to-receive')));
    await tester.pumpAndSettle();
    expect(find.text("This phone can't tap to pay"), findsOneWidget);
    expect(find.byKey(const Key('pay-qr')), findsOneWidget);
    expect(nfc.sharing, isNull);
  });

  testWidgets('write a locked sticker for a shop, after one that fails', (tester) async {
    final (app, api, nfc) = await signedInApp();
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    final account = (await api.wallet()).accountNumber;

    await openMore(tester, 'Tap-to-pay sticker for your shop');
    await tester.enterText(find.byKey(const Key('sticker-name')), "Mama Put's");
    await tester.pump();

    nfc.writeError = 'This sticker is locked. Use a blank one.';
    await tester.tap(find.byKey(const Key('sticker-write')));
    await settle(tester);
    expect(find.byKey(const Key('sticker-hold')), findsOneWidget);
    nfc.tap('');
    await settle(tester);
    expect(find.text('This sticker is locked. Use a blank one.'), findsOneWidget);
    expect(nfc.written, isNull);

    nfc.writeError = null;
    await tester.tap(find.byKey(const Key('sticker-write')));
    await settle(tester);
    nfc.tap('');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticker-done')), findsOneWidget);
    expect(nfc.lockedSticker, isTrue);
    final code = PayCode.parse(nfc.written!)!;
    expect(code.accountNumber, account);
    expect(code.bankCode, PayCode.partnerBank);
    expect(code.note, "Mama Put's");
    expect(code.amount, 0);
  });

  testWidgets('a sticker that opened the app goes straight to paying it', (tester) async {
    final nfc = FakeNfc()..launch = const PayCode(bankCode: '058', accountNumber: '0123456781').encode();
    final (app, _, _) = await signedInApp(nfc: nfc);
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(find.text('DEMO USER 6781'), findsOneWidget);

    // And one tapped while the app is open on another screen.
    await tester.pageBack();
    await tester.pumpAndSettle();
    nfc.tap(const PayCode(bankCode: '058', accountNumber: '0123456782').encode());
    await tester.pumpAndSettle();
    expect(find.text('DEMO USER 6782'), findsOneWidget);
  });

  group('on iPhone', () {
    final iPhone = TargetPlatformVariant.only(TargetPlatform.iOS);

    testWidgets('closing the scan sheet offers to tap again', (tester) async {
      final (app, _, nfc) = await signedInApp();
      await tester.pumpWidget(app);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('tap')));
      await settle(tester);
      expect(find.textContaining('top of your iPhone'), findsOneWidget);
      expect(find.byKey(const Key('tap-again')), findsNothing);

      nfc.closeSheet();
      await settle(tester);
      expect(nfc.waiting, isFalse);
      await tester.tap(find.byKey(const Key('tap-again')));
      await settle(tester);
      expect(nfc.waiting, isTrue);
      expect(find.byKey(const Key('tap-again')), findsNothing);

      nfc.tap(const PayCode(bankCode: '058', accountNumber: '0123456781').encode());
      await tester.pumpAndSettle();
      expect(find.text('DEMO USER 6781'), findsOneWidget);
    }, variant: iPhone);

    testWidgets('tap to receive explains iPhones and shows the QR code', (tester) async {
      final (app, _, nfc) = await signedInApp(nfc: FakeNfc(canShare: false));
      await tester.pumpWidget(app);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Add money'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('tap-to-receive')));
      await tester.tap(find.byKey(const Key('tap-to-receive')));
      await tester.pumpAndSettle();
      expect(find.text("iPhones can't be tapped to pay"), findsOneWidget);
      expect(find.byKey(const Key('pay-qr')), findsOneWidget);
      expect(nfc.sharing, isNull);
    }, variant: iPhone);

    testWidgets('closing the sheet while writing a sticker goes back quietly', (tester) async {
      final (app, _, nfc) = await signedInApp();
      await tester.pumpWidget(app);
      await tester.pumpAndSettle();

      await openMore(tester, 'Tap-to-pay sticker for your shop');
      await tester.tap(find.byKey(const Key('sticker-write')));
      await settle(tester);
      expect(find.text('Hold the sticker to the top of your iPhone'), findsOneWidget);
      nfc.closeSheet();
      await settle(tester);
      expect(find.byKey(const Key('sticker-write')), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(nfc.written, isNull);
    }, variant: iPhone);
  });
}
