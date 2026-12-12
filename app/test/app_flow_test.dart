import 'package:avora/src/api/demo_api.dart';
import 'package:avora/src/api/models.dart';
import 'package:avora/src/app.dart';
import 'package:avora/src/credentials.dart';
import 'package:avora/src/pay_code.dart';
import 'package:avora/src/recipients.dart';
import 'package:avora/src/money.dart';
import 'package:avora/src/screens/send_screen.dart';
import 'package:avora/src/screens/wealth_screens.dart';
import 'package:avora/src/security.dart';
import 'package:avora/src/api/api.dart';
import 'package:avora/src/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> typeOnPad(WidgetTester tester, String digits) async {
  for (final d in digits.split('')) {
    await tester.tap(find.byKey(Key('key-$d')).last);
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<(DemoAvoraApi, Credentials, RecentRecipients)> demo() async {
  final store = MemoryKeyValueStore();
  final creds = await Credentials.load(store);
  return (DemoAvoraApi(credentials: creds), creds, await RecentRecipients.load(store));
}

Future<void> signedIn(DemoAvoraApi api) async {
  final c = await api.startOtp('08031234567');
  await api.verify(challengeId: c, code: DemoAvoraApi.code, pin: '135790');
}

/// Says yes to every fingerprint check and counts them.
class FakeBiometrics implements Biometrics {
  int asked = 0;

  @override
  Future<bool> available() async => true;
  @override
  Future<bool> authenticate(String reason) async {
    asked++;
    return true;
  }
}

/// Scrolls the visible page until [f] is on screen and clear of the bars.
Future<void> scrollTo(WidgetTester tester, Finder f) async {
  await tester.scrollUntilVisible(f, 200, scrollable: find.byType(Scrollable).first);
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
}

/// Activity opens from "See all" under Home's recent activity.
Future<void> openActivity(WidgetTester tester) async {
  await tester.scrollUntilVisible(find.byKey(const Key('see-all')), 200, scrollable: find.byType(Scrollable).first);
  await tester.ensureVisible(find.byKey(const Key('see-all')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('see-all')));
  await tester.pumpAndSettle();
}

Future<void> openMe(WidgetTester tester, Key item) async {
  await tester.tap(find.text('Me'));
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(find.byKey(item), 200, scrollable: find.byType(Scrollable).last);
  // Bring it clear of the navigation bar before tapping.
  await tester.ensureVisible(find.byKey(item));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(item));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    // A phone-sized screen, so the number pads fit.
    TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first
      ..physicalSize = const Size(1170, 2532)
      ..devicePixelRatio = 3;
  });

  testWidgets('sign up, send money, see the receipt, send again, sign out', (tester) async {
    final (api, creds, recipients) = await demo();
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));

    // Sign up.
    await tester.tap(find.byKey(const Key('get-started')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('phone')), '0803 123 4567');
    await tester.tap(find.byKey(const Key('continue')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, DemoAvoraApi.code);
    await typeOnPad(tester, '135790');
    expect(find.text('₦50,000.00'), findsOneWidget);

    // Send ₦2,500 to a GTBank account.
    await tester.tap(find.byKey(const Key('send')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bank')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('bank-search')), 'gt');
    await tester.pumpAndSettle();
    await tester.tap(find.text('GTBank'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('account')), '0123456781');
    await tester.pumpAndSettle();
    expect(find.text('DEMO USER 6781'), findsOneWidget);
    await tester.tap(find.byKey(const Key('next')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '2500');
    expect(find.textContaining('2,500'), findsWidgets);
    await tester.tap(find.byKey(const Key('review')));
    await tester.pumpAndSettle();
    expect(find.text('Free'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Delivered'), findsOneWidget);
    expect(find.byKey(const Key('share')), findsOneWidget);

    // Share opens the branded receipt, with image and PDF.
    await tester.tap(find.byKey(const Key('share')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-document')), findsOneWidget);
    expect(find.byKey(const Key('receipt-logo')), findsOneWidget);
    expect(find.text('Transaction Receipt'), findsOneWidget);
    expect(find.text('Beneficiary:'), findsOneWidget);
    expect(find.text('Sender:'), findsOneWidget);
    expect(find.byKey(const Key('share-image')), findsOneWidget);
    expect(find.byKey(const Key('share-pdf')), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Back home: balance, activity and "Send again" show it.
    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();
    expect(find.text('₦47,500.00'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Send again'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Send again'), findsOneWidget);
    expect(recipients.items.single.accountNumber, '0123456781');

    // Activity tab filters.
    await openActivity(tester);
    expect(find.text('Transfer to DEMO USER 6781 (0123456781)'), findsOneWidget);
    await tester.tap(find.text('Money in').last);
    await tester.pumpAndSettle();
    expect(find.text('Transfer to DEMO USER 6781 (0123456781)'), findsNothing);
    expect(find.text('Welcome credit (demo money)'), findsWidgets);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Sign out from Me returns to the welcome screen and forgets recipients.
    await tester.tap(find.text('Me'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const Key('sign-out')), 200, scrollable: find.byType(Scrollable).last);
    await tester.ensureVisible(find.byKey(const Key('sign-out')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sign-out')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-sign-out')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('get-started')), findsOneWidget);
    expect(recipients.items, isEmpty);
  });

  testWidgets('a wrong PIN shakes and lets you try again', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.logout();
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.tap(find.byKey(const Key('get-started')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('phone')), '08031234567');
    await tester.tap(find.byKey(const Key('continue')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, DemoAvoraApi.code);
    await typeOnPad(tester, '111111');
    expect(find.text('That PIN is wrong.'), findsOneWidget);
    await typeOnPad(tester, '135790');
    expect(find.byKey(const Key('balance')), findsOneWidget);
  });

  testWidgets('buy data and see the receipt', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('action-data')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('biller-airtel-data')));
    await tester.enterText(find.byKey(const Key('bill-customer')), '08021234567');
    await tester.tap(find.byKey(const Key('plan-airtel-2gb-7d')));
    await tester.pumpAndSettle();
    expect(find.text('Pay ₦1,500.00'), findsOneWidget);
    expect(find.byKey(const Key('cashback-note')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    expect(find.text('+₦60.00'), findsOneWidget); // 4% on Airtel data
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Successful'), findsOneWidget);
    expect(find.text('Data sent to 08021234567.'), findsOneWidget);
    expect(find.text('+₦60.00 to your wallet'), findsOneWidget);

    // ₦1,500 for the bundle, ₦45 (3%) back.
    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();
    expect(find.text('₦48,560.00'), findsOneWidget);
  });

  testWidgets('electricity shows the meter name and a token', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('action-electricity')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('bill-customer')), '45123456781');
    await tester.pumpAndSettle();
    expect(find.text('DEMO CUSTOMER 6781'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('bill-amount')), '5000');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Electricity token'), findsOneWidget);
    expect(find.byKey(const Key('highlight')), findsOneWidget);
  });

  testWidgets('a declined transfer says the money came back', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.send(
      bankCode: '058',
      accountNumber: '0123456780',
      amount: 1000,
      narration: '',
      pin: '135790',
      idempotencyKey: 'x',
    );

    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();
    await openActivity(tester);
    await tester.tap(find.textContaining('Refund:'));
    await tester.pumpAndSettle();
    expect(find.text("Didn't go through"), findsOneWidget);
    expect(find.text('beneficiary bank declined'), findsOneWidget);
  });

  testWidgets('open a goal, add money, see it on the Savings tab', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Savings').last);
    await tester.pumpAndSettle();
    expect(find.text('Interest-free'), findsOneWidget);
    await tester.tap(find.byKey(const Key('new-goal')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rent'));
    await tester.enterText(find.byKey(const Key('pot-target')), '100000');
    await tester.enterText(find.byKey(const Key('pot-amount')), '10000');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pot-create')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('Rent'));
    expect(find.text('Rent'), findsOneWidget);
    expect(find.text('10% of ₦100,000.00'), findsOneWidget);

    await tester.ensureVisible(find.text('Rent'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rent'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pot-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('move-amount')), '5000');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('move-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pot-balance')), findsOneWidget);
    expect(find.text('₦15,000.00'), findsWidgets);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('savings-total')),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('savings-total')), findsOneWidget);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit - 1500000);
  });

  testWidgets('breaking a locked plan early asks first', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.createPot(kind: PotKind.locked, name: 'School fees', lockDays: 365, amount: 2000000, idempotencyKey: 'k');
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Savings').last);
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('School fees'));
    await tester.tap(find.text('School fees'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pot-break')));
    await tester.pumpAndSettle();
    expect(find.text('Break this plan?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-break')));
    await tester.pumpAndSettle();
    expect(find.text('Closed'), findsWidgets);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit);
  });

  testWidgets('verify a BVN on the Limits screen to reach Tier 2', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('limits'));
    expect(find.text('Tier 1'), findsOneWidget);
    await tester.tap(find.byKey(const Key('verify-bvn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('id-number')), '22212345670');
    await tester.enterText(find.byKey(const Key('dob')), '14031994');
    await tester.pump();
    expect(find.text('14/03/1994'), findsOneWidget);
    // Nothing is checked until the customer agrees.
    expect(tester.widget<PrimaryButton>(find.byKey(const Key('id-submit'))).onPressed, isNull);
    await tester.tap(find.byKey(const Key('kyc-consent')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('id-submit')));
    await tester.pumpAndSettle();
    expect(find.textContaining("don't match"), findsOneWidget);
    await tester.enterText(find.byKey(const Key('id-number')), '22212345671');
    await tester.pump();
    await tester.tap(find.byKey(const Key('id-submit')));
    await tester.pumpAndSettle();
    // NIBSS's approval step: pick where the code goes, then type it.
    expect(find.text('0803***5671'), findsOneWidget);
    await tester.tap(find.byKey(const Key('bvn-contact-email')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('bvn-send')));
    await tester.pumpAndSettle();
    expect(find.textContaining('We sent it to d*****@example.com'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('bvn-code')), '111111');
    await tester.pump();
    await tester.tap(find.byKey(const Key('bvn-verify')));
    await tester.pumpAndSettle();
    expect(find.textContaining('That code is wrong'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('bvn-code')), DemoAvoraApi.bvnCode);
    await tester.pump();
    await tester.tap(find.byKey(const Key('bvn-verify')));
    await tester.pumpAndSettle();
    expect(find.text('Tier 2'), findsOneWidget);
    expect(find.text('₦200,000.00'), findsOneWidget);
    expect(find.byKey(const Key('legal-name')), findsOneWidget);
    final k = await api.kycStatus();
    expect(k.bvnVerified, isTrue);
    expect(k.legalName, isNotEmpty);
    // A second ID must carry the same birthday.
    await expectLater(
      api.verifyKyc(kind: 'nin', number: '12345678901', dateOfBirth: '1990-01-01'),
      throwsA(isA<ApiException>().having((e) => e.code, 'code', 'kyc_mismatch')),
    );
  });

  testWidgets('the bell shows unread notifications and clears them', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    expect(find.descendant(of: find.byKey(const Key('bell')), matching: find.text('2')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bell')));
    await tester.pumpAndSettle();
    expect(find.text('Welcome to Avora'), findsOneWidget);
    expect(find.text('Tolu Adeyemi (@tolu) asked you for ₦2,500.00'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const Key('bell')), matching: find.text('2')), findsNothing);
  });

  testWidgets('change PIN: wrong confirmation, then the new PIN works', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('security'));
    await tester.tap(find.byKey(const Key('change-pin')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('New PIN'), findsOneWidget);
    await typeOnPad(tester, '246810');
    await typeOnPad(tester, '246811');
    expect(find.textContaining("don't match"), findsOneWidget);
    await typeOnPad(tester, '246810');
    await typeOnPad(tester, '246810');
    expect(find.text('PIN changed. Your other phones were signed out.'), findsOneWidget);
    await api.verifyPin('246810');
  });

  testWidgets('the app locks after time away and opens with the PIN', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    final security = Security.inMemory();
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients, security: security));
    await tester.pumpAndSettle();

    final now = DateTime.now();
    security.left(now);
    security.returned(now.add(const Duration(seconds: 10)), signedIn: true);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('lock-screen')), findsNothing); // under a minute

    security.left(now);
    security.returned(now.add(const Duration(minutes: 2)), signedIn: true);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('lock-screen')), findsOneWidget);
    await typeOnPad(tester, '111111');
    expect(find.text('That PIN is wrong.'), findsOneWidget);
    await typeOnPad(tester, '135790');
    expect(find.byKey(const Key('lock-screen')), findsNothing);
    expect(find.byKey(const Key('balance')), findsOneWidget);
  });

  testWidgets('turn on fingerprint, then unlock and pay with it', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    final bio = FakeBiometrics();
    final security = Security.inMemory(biometrics: bio);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients, security: security));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('security'));
    await tester.tap(find.byKey(const Key('biometrics')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(security.biometricsOn, isTrue);
    expect(bio.asked, 1);
    await tester.pump(const Duration(seconds: 5)); // let the snackbar go
    await tester.pumpAndSettle();

    // Locking asks for the fingerprint straight away.
    security.lock();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('lock-screen')), findsNothing);
    expect(bio.asked, 2);

    // A payment is approved by fingerprint instead of the PIN.
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('action-airtime')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('biller-mtn-airtime')));
    await tester.enterText(find.byKey(const Key('bill-customer')), '08031234567');
    await tester.enterText(find.byKey(const Key('bill-amount')), '500');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Successful'), findsOneWidget);
    expect(bio.asked, 3);

    // Signing out forgets the stored PIN.
    await api.logout();
    await tester.pumpAndSettle();
    expect(security.biometricsOn, isFalse);
  });

  testWidgets('request money shows a QR code with the amount', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add money'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pay-qr')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('request-money')));
    await tester.tap(find.byKey(const Key('request-money')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('request-amount')), '5,000');
    await tester.enterText(find.byKey(const Key('request-note')), 'lunch');
    await tester.pumpAndSettle();
    expect(find.text('Scan with Avora to pay ₦5,000.00 for lunch'), findsOneWidget);
  });

  testWidgets('a scanned code fills in the account, name, amount and note', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => const SendScreen(
          payCode: PayCode(bankCode: '058', accountNumber: '0123456781', amount: 350000, note: 'Suya'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('GTBank'), findsOneWidget);
    expect(find.text('DEMO USER 6781'), findsOneWidget);
    await tester.tap(find.byKey(const Key('next')));
    await tester.pumpAndSettle();
    expect(find.textContaining('3,500'), findsWidgets);
    expect(find.text('Suya'), findsOneWidget);
  });

  testWidgets('help centre search, then chat with the assistant', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('help'));
    await tester.enterText(find.byKey(const Key('help-search')), 'PIN');
    await tester.pumpAndSettle();
    expect(find.text("I forgot my PIN or it's locked"), findsOneWidget);
    expect(find.text('How much do transfers cost?'), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('open-chat')));
    await tester.tap(find.byKey(const Key('open-chat')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chat-input')), 'how do I raise my limit');
    await tester.tap(find.byKey(const Key('chat-send')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Each account tier has a daily limit'), findsOneWidget);
  });

  testWidgets('invite friends shows your code and takes a friend\'s', (tester) async {
    final (api, creds, recipients) = await demo();
    final c = await api.startOtp('08020000001');
    await api.verify(challengeId: c, code: DemoAvoraApi.code, pin: '135790');
    final friendCode = (await api.referrals()).code;
    await api.logout();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('invite'));
    expect(find.byKey(const Key('invite-code')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('join-code')), 'AVNOPE00');
    await tester.pump();
    await tester.tap(find.byKey(const Key('join-submit')));
    await tester.pumpAndSettle();
    expect(find.textContaining("don't recognise"), findsOneWidget);
    await tester.enterText(find.byKey(const Key('join-code')), friendCode);
    await tester.pump();
    await tester.tap(find.byKey(const Key('join-submit')));
    await tester.pumpAndSettle();
    expect(find.text('You joined with $friendCode'), findsOneWidget);
  });

  testWidgets('claim a tag, then send to another Avora user for free', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    // Claim @ada from the Home card.
    await tester.scrollUntilVisible(find.byKey(const Key('claim-tag')), 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.byKey(const Key('claim-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('claim-tag')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('profile-name')), 'Ada Obi');
    await tester.enterText(find.byKey(const Key('profile-tag')), 'tolu');
    await tester.tap(find.byKey(const Key('profile-save')));
    await tester.pumpAndSettle();
    expect(find.textContaining('taken'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('profile-tag')), 'ada');
    await tester.tap(find.byKey(const Key('profile-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('claim-tag')), findsNothing);

    // Find Tolu by tag and send ₦1,200 with no fee.
    await tester.tap(find.byKey(const Key('action-to avora')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('avora-to')), '@tolu');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('Tolu Adeyemi'), findsOneWidget);
    // Let the "saved" message go so it doesn't cover the button.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('avora-next')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '1200');
    await tester.tap(find.byKey(const Key('review')));
    await tester.pumpAndSettle();
    expect(find.text('Send on Avora'), findsOneWidget);
    expect(find.text('Free'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Sent'), findsOneWidget);
    expect(recipients.items.single.accountNumber, '@tolu');

    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const Key('balance')), -200, scrollable: find.byType(Scrollable).first);
    expect(find.text('₦48,800.00'), findsOneWidget);
    await openActivity(tester);
    await tester.tap(find.text('To Tolu Adeyemi (@tolu)'));
    await tester.pumpAndSettle();
    expect(find.text('Sent'), findsOneWidget);
  });

  testWidgets('fund a betting wallet by user ID, and buy a WAEC PIN', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('action-betting')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('adults-note')), findsOneWidget);
    await tester.tap(find.byKey(const Key('biller-sportybet')));
    await tester.enterText(find.byKey(const Key('bill-customer')), 'SB4821');
    await tester.pumpAndSettle();
    expect(find.text('DEMO CUSTOMER 4821'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('bill-amount')), '2000');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    expect(find.textContaining('18+'), findsWidgets);
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Your SportyBet wallet has been funded.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('action-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Exam PINs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('biller-waec')));
    await tester.enterText(find.byKey(const Key('bill-customer')), '08031234567');
    await tester.tap(find.byKey(const Key('plan-waec-result')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Your Result checker PIN'), findsOneWidget);
    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();
    await tester.pageBack(); // from All services
    await tester.pumpAndSettle();
    expect(find.text('₦44,100.00'), findsOneWidget);
  });

  testWidgets('see where the money went and set a budget', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.payBill(
      billerId: 'mtn-data',
      planCode: 'mtn-10gb-30d',
      customer: '08031234567',
      amount: 0,
      pin: '135790',
      idempotencyKey: 'd',
    );
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openActivity(tester);
    expect(
      find.descendant(of: find.byKey(const Key('insights-card')), matching: find.text('₦4,500.00')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('insights-card')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('spent')), findsOneWidget);
    expect(find.text('₦4,500.00'), findsWidgets);
    expect(find.byKey(const Key('cat-data')), findsOneWidget);

    // A ₦5,000 monthly budget leaves ₦500.
    await tester.tap(find.byKey(const Key('budget-all')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('budget-amount')), '5000');
    await tester.pump();
    await tester.tap(find.byKey(const Key('budget-save')));
    await tester.pumpAndSettle();
    expect(find.text('₦500 left'), findsOneWidget);

    // A data budget shows on its row.
    await tester.tap(find.byKey(const Key('cat-data')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('budget-amount')), '4000');
    await tester.pump();
    await tester.tap(find.byKey(const Key('budget-save')));
    await tester.pumpAndSettle();
    expect(find.textContaining('budget ₦4,000'), findsOneWidget);
    expect(await api.budgets(), {allSpending: 500000, 'data': 400000});

    // Last month was empty.
    await tester.tap(find.byKey(const Key('month-prev')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Nothing spent'), findsOneWidget);
  });

  testWidgets('get a card, see its number, freeze it, and watch a payment get declined', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cards'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('card-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Netflix'));
    await tester.tap(find.byKey(const Key('card-name-save')));
    await tester.pumpAndSettle();
    final card = (await api.cards()).cards.single;
    expect(find.byKey(Key('card-${card.last4}')), findsOneWidget);

    await tester.tap(find.byKey(const Key('card-details')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(
      find.descendant(of: find.byKey(const Key('card-number')), matching: find.textContaining(card.last4)),
      findsOneWidget,
    );
    await tester.tapAt(const Offset(200, 80)); // close the sheet
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('card-freeze')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('card-frozen')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('card-test-pay')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('card-test-pay')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('merchant-Netflix')));
    await tester.pumpAndSettle();
    expect(find.text('Declined: card frozen'), findsOneWidget);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit);
  });

  testWidgets('turn on round-ups from Savings', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.createPot(kind: PotKind.goal, name: 'Change jar', idempotencyKey: 'p');
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Savings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('roundup')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('₦1,000'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('roundup-save')));
    await tester.pumpAndSettle();
    expect(find.textContaining('next ₦1,000, into Change jar'), findsOneWidget);
    expect((await api.roundUp()).step, 100000);
  });

  testWidgets('schedule a weekly payment, then run it now', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('me-schedules'));
    expect(find.text('Set it once, never forget'), findsOneWidget);
    await tester.tap(find.byKey(const Key('schedule-new')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('schedule-to')), '@tolu');
    await tester.enterText(find.byKey(const Key('schedule-amount')), '2000');
    await tester.enterText(find.byKey(const Key('schedule-name')), 'Pocket money');
    await tester.tap(find.byKey(const Key('freq-weekly')));
    await tester.pumpAndSettle();
    expect(find.textContaining('₦2,000 every week: '), findsOneWidget);
    await tester.tap(find.byKey(const Key('schedule-save')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // It starts today, so it paid as soon as the list loaded.
    expect(find.byKey(const Key('schedule-Pocket money')), findsOneWidget);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit - 200000);
    await tester.tap(find.byKey(const Key('schedule-Pocket money')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-run')));
    await tester.pumpAndSettle();
    expect(find.text('Paid ₦2,000'), findsOneWidget);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit - 400000);

    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.byKey(const Key('schedule-Pocket money')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-pause')));
    await tester.pumpAndSettle();
    expect(find.text('Paused'), findsWidgets);
  });

  testWidgets("pay a friend's split, then split a bill of your own", (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Split a bill'));
    await tester.pumpAndSettle();
    expect(find.text('Waiting on you'), findsOneWidget);
    await tester.tap(find.byKey(const Key('split-Suya night')));
    await tester.pumpAndSettle();
    expect(find.text('Your share: ₦2,500'), findsOneWidget);
    await tester.tap(find.byKey(const Key('split-pay')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('You paid ₦2,500'), findsOneWidget);
    expect(find.byKey(const Key('split-pay')), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Answered'), findsOneWidget);

    await tester.tap(find.byKey(const Key('split-new')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('split-title')), 'Dinner');
    await tester.enterText(find.byKey(const Key('split-total')), '9000');
    for (final who in ['@tolu', '@chidi']) {
      await tester.enterText(find.byKey(const Key('split-person')), who);
      await tester.tap(find.byKey(const Key('split-add')));
      await tester.pumpAndSettle();
    }
    expect(find.text('₦3,000.00'), findsNWidgets(2));
    expect(find.textContaining('You cover ₦3,000.00'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5)); // let the snackbar go
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('split-send')));
    await tester.pumpAndSettle();
    expect(find.text('₦0 of ₦6,000 back'), findsOneWidget);
    expect((await api.splits()).first.title, 'Dinner');
  });

  testWidgets('freeze the account from Me, see a payment refused, unfreeze with the PIN', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('me-freeze'));
    expect(find.text('Your account is open'), findsOneWidget);
    await tester.tap(find.byKey(const Key('freeze')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-freeze')));
    await tester.pumpAndSettle();
    expect(find.text('Your account is frozen'), findsOneWidget);
    expect(await api.frozen(), isTrue);

    await tester.tap(find.byKey(const Key('unfreeze')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Your account is open'), findsOneWidget);
    expect(await api.frozen(), isFalse);
  });

  testWidgets('statements show this month and last month', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('statements'));
    expect(find.text('Closing balance'), findsOneWidget);
    expect(find.text('₦50,000.00'), findsWidgets);
    expect(find.text('1 transactions'), findsOneWidget);
    await tester.tap(find.byKey(const Key('period-lastMonth')));
    await tester.pumpAndSettle();
    expect(find.text('Nothing moved in these dates.'), findsOneWidget);
  });

  testWidgets('report a problem from a receipt and see it under My reports', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.send(
      bankCode: '058',
      accountNumber: '0123456781',
      amount: 150000,
      narration: '',
      pin: '135790',
      idempotencyKey: 'x',
    );
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openActivity(tester);
    await tester.tap(find.textContaining('DEMO USER 6781').first);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('report-problem')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('report-problem')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reason-not_received')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('problem-details')), 'Mum says nothing came');
    await tester.tap(find.byKey(const Key('send-report')));
    await tester.pumpAndSettle();
    expect(find.text("Report sent. We'll reply in your notifications."), findsOneWidget);
    await tester.pump(const Duration(seconds: 5)); // let the message go
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('done')));
    await tester.pumpAndSettle();
    await tester.pageBack(); // the Activity page
    await tester.pumpAndSettle();
    await openMe(tester, const Key('my-reports'));
    expect(find.text('Looking into it'), findsOneWidget);
    expect(find.text('Mum says nothing came'), findsOneWidget);
  });

  testWidgets('start a savings circle, friends join, start it and pay round 1', (tester) async {
    final store = MemoryKeyValueStore();
    final creds = await Credentials.load(store);
    final recipients = await RecentRecipients.load(store);
    var now = DateTime.now();
    final api = DemoAvoraApi(credentials: creds, clock: () => now);
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Savings').last);
    await tester.pumpAndSettle();
    await scrollTo(tester, find.byKey(const Key('savings-circles')));
    await tester.tap(find.byKey(const Key('savings-circles')));
    await tester.pumpAndSettle();
    expect(find.text('Ajo, without the worry'), findsOneWidget);
    await tester.tap(find.byKey(const Key('circle-new')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('circle-name')), 'Office ajo');
    await tester.enterText(find.byKey(const Key('circle-amount')), '5000');
    for (final who in ['@tolu', '@chidi']) {
      await tester.enterText(find.byKey(const Key('circle-person')), who);
      await tester.tap(find.byKey(const Key('circle-add')));
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('3 people × ₦5,000 = a ₦15,000 pot every month'), findsOneWidget);
    await tester.tap(find.byKey(const Key('circle-create')));
    await tester.pumpAndSettle();
    expect(find.textContaining('1 of 3 have joined'), findsOneWidget);

    // The demo friends join a few seconds later.
    now = now.add(const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 5)); // let the message go
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('circle-Office ajo')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('circle-start')));
    await tester.pumpAndSettle();
    expect(find.text('₦0 of ₦15,000 in'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5)); // let the message go
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('circle-pay')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('₦5,000 of ₦15,000 in'), findsOneWidget);
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit - 500000);
  });

  testWidgets('All services: search finds savings circles', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('services-search')), 'ajo');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('service-circles')), findsOneWidget);
    expect(find.byKey(const Key('service-airtime')), findsNothing);
    await tester.tap(find.byKey(const Key('service-circles')));
    await tester.pumpAndSettle();
    expect(find.text('Savings circles'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('services-search')), '');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('service-circles-recent')), findsOneWidget);
  });

  testWidgets('report money sent to the wrong account from the help centre', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.send(
      bankCode: '058',
      accountNumber: '0123456781',
      amount: 150000,
      narration: '',
      pin: '135790',
      idempotencyKey: 'x',
    );
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await openMe(tester, const Key('help'));
    await tester.tap(find.byKey(const Key('help-wrong-account')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pick-payment-0')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Report it today'), findsOneWidget);
    await tester.tap(find.byKey(const Key('send-report')));
    await tester.pumpAndSettle();
    expect(find.text("Report sent. We'll reply in your notifications."), findsOneWidget);
    expect((await api.problemReports()).single.reason, ProblemReason.wrongAccount);
  });

  testWidgets('Home shows what Avora paid you after cashback', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    final mtn = (await api.billers()).firstWhere((b) => b.category == BillCategory.airtime);
    await api.payBill(billerId: mtn.id, customer: '08031234567', amount: 100000, pin: '135790', idempotencyKey: 'b');
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    expect(find.text('Avora paid you ₦40.00 this month'), findsOneWidget);
    await tester.tap(find.byKey(const Key('earned-strip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('earned-month')), findsOneWidget);
    expect(find.text('₦40.00'), findsWidgets);
  });

  testWidgets('check in from Home, then use a voucher at checkout from the Rewards tab', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    // Cashback badges on Home, and a one-tap check-in.
    expect(find.byKey(const Key('badge-airtime')), findsOneWidget);
    expect(find.text('Check in today for ₦10'), findsOneWidget);
    await tester.tap(find.byKey(const Key('home-checkin')));
    await tester.pumpAndSettle();
    expect(find.text('You got ₦10 for checking in'), findsOneWidget);
    expect(find.text('1-day streak'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // The Rewards tab: claim the welcome voucher, then use it on data.
    await tester.tap(find.text('Rewards'));
    await tester.pumpAndSettle();
    expect(find.text('Come back tomorrow for ₦10'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const Key('claim-task-welcome')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.byKey(const Key('claim-task-welcome')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('claim-task-welcome')));
    await tester.pumpAndSettle();
    expect(find.text('You got a ₦100 data voucher'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    final voucher = (await api.rewards()).vouchers.single;
    await tester.scrollUntilVisible(
      find.byKey(Key('voucher-card-${voucher.id}')),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.descendant(of: find.byKey(Key('voucher-card-${voucher.id}')), matching: find.text('Use')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('bill-customer')), '08031234567');
    await tester.tap(find.byKey(const Key('plan-mtn-1gb-1d')));
    await tester.pumpAndSettle();
    expect(find.text('Voucher: ₦100.00 off'), findsOneWidget);
    expect(find.text('Pay ₦400.00'), findsOneWidget);
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    expect(find.text('−₦100.00'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Successful'), findsOneWidget);
    expect((await api.rewards()).vouchers, isEmpty);
  });

  testWidgets('see how savings grow, and turn on auto-save', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await api.createPot(kind: PotKind.goal, name: 'Rainy day', amount: 1000000, idempotencyKey: 'g');
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Savings').last);
    await tester.pumpAndSettle();
    expect(find.text('Goal pots grow every day'), findsOneWidget);

    await tester.scrollUntilVisible(find.byKey(const Key('growth')), 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.byKey(const Key('growth')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('growth')));
    await tester.pumpAndSettle();
    // ₦50,000 and ₦20,000 a month for a year: ₦270,000 in, plus profit.
    expect(
      find.text('You put in ₦270,000.00 · profit ${formatNaira(growDaily(5000000, 2000000, 12, 800) - 27000000)}'),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.byKey(const Key('autosave')), 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.byKey(const Key('autosave')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('autosave')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('autosave-keep')), '10000');
    await tester.tap(find.byKey(const Key('autosave-save')));
    await tester.pumpAndSettle();
    expect(find.text('Auto-save is on'), findsOneWidget);
    expect((await api.autoSave()).keep, 1000000);
  });

  testWidgets('pay a Remita RRR and buy motor insurance by plate number', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('services-search')), 'rrr');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('service-government')));
    await tester.pumpAndSettle();
    expect(find.text('Government and tax'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('bill-customer')), '123456789012');
    await tester.enterText(find.byKey(const Key('bill-amount')), '25000');
    await tester.pumpAndSettle();
    expect(find.text('DEMO CUSTOMER 9012'), findsOneWidget);
    await tester.tap(find.byKey(const Key('bill-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('Successful'), findsOneWidget);

    final motor = await api.payBill(
      billerId: 'motor3p',
      planCode: 'motor3p-car',
      customer: 'LND123AB',
      amount: 0,
      pin: '135790',
      idempotencyKey: 'm',
    );
    expect((motor.status, motor.amount, motor.cashback), (BillStatus.success, 1500000, 30000));
  });

  testWidgets('airtime for many numbers with one PIN', (tester) async {
    final (api, creds, recipients) = await demo();
    await signedIn(api);
    await tester.pumpWidget(AvoraApp(api: api, credentials: creds, recipients: recipients));
    await tester.pumpAndSettle();

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('services-search')), 'family');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('service-bulk-airtime')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('bulk-amount')), '1000');
    await tester.enterText(find.byKey(const Key('bulk-phone-0')), '08031234567');
    await tester.enterText(find.byKey(const Key('bulk-phone-1')), '08051234567');
    await tester.tap(find.byKey(const Key('bulk-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('bulk-phone-2')), '08021234560'); // declined in the demo
    await tester.pumpAndSettle();
    expect(find.text('Pay ₦3,000.00'), findsOneWidget);
    await tester.tap(find.byKey(const Key('bulk-continue')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm')));
    await tester.pumpAndSettle();
    await typeOnPad(tester, '135790');
    expect(find.text('2 of 3 numbers topped up'), findsOneWidget);
    // ₦40 + ₦60 cashback; the declined ₦1,000 came back.
    expect((await api.wallet()).balance, DemoAvoraApi.welcomeCredit - 200000 + 4000 + 6000);
  });
}
