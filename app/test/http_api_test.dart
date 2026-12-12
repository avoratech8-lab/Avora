import 'dart:convert';

import 'package:avora/src/api/api.dart';
import 'package:avora/src/api/http_api.dart';
import 'package:avora/src/api/models.dart';
import 'package:avora/src/credentials.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late Credentials creds;
  late List<http.Request> requests;

  HttpAvoraApi apiWith(http.Response Function(http.Request) handler) {
    requests = [];
    return HttpAvoraApi(
      baseUrl: Uri.parse('https://api.example.test'),
      credentials: creds,
      client: MockClient((r) async {
        requests.add(r);
        return handler(r);
      }),
    );
  }

  http.Response json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  setUp(() async => creds = await Credentials.load(MemoryKeyValueStore()));

  test('verify stores the token and later calls send it with the device id', () async {
    final api = apiWith(
      (r) => switch (r.url.path) {
        '/v1/auth/verify' => json({'token': 'tok', 'user_id': 1, 'wallet_id': 7, 'new_user': true, 'new_device': true}),
        '/v1/me/wallet' => json({'id': 7, 'user_ref': 'u', 'account_number': '9012345678', 'balance': 150}),
        _ => json({}, 404),
      },
    );

    final s = await api.verify(challengeId: 'c', code: '123456', pin: '135790');
    expect(s.walletId, 7);
    expect(creds.token, 'tok');
    expect(jsonDecode(requests.single.body), {'challenge_id': 'c', 'code': '123456', 'pin': '135790'});

    final w = await api.wallet();
    expect(w.balance, 150);
    expect(requests.last.headers['Authorization'], 'Bearer tok');
    expect(requests.last.headers['X-Device-ID'], creds.deviceId);
  });

  test('send passes the idempotency key and parses the transfer', () async {
    await creds.setToken('tok');
    final api = apiWith(
      (r) => json({
        'id': 'abc',
        'wallet_id': 7,
        'bank_code': '058',
        'account_number': '0123456781',
        'account_name': 'ADA OBI',
        'narration': 'rent',
        'amount': 500000,
        'fee': 0,
        'status': 'sent',
        'created_at': '2026-10-23T10:00:00Z',
        'updated_at': '2026-10-23T10:00:00Z',
      }),
    );

    final t = await api.send(
      bankCode: '058',
      accountNumber: '0123456781',
      amount: 500000,
      narration: 'rent',
      pin: '135790',
      idempotencyKey: 'k1',
    );
    expect(t.accountName, 'ADA OBI');
    expect(t.isFinal, isFalse);
    expect(requests.single.headers['Idempotency-Key'], 'k1');
    expect(jsonDecode(requests.single.body)['amount'], 500000);
  });

  test('quote sends the amount as a query parameter', () async {
    await creds.setToken('tok');
    final api = apiWith((r) => json({'amount': 100, 'fee': 1000, 'total': 1100, 'free_transfers_left': 0}));
    final q = await api.quote(100);
    expect(q.total, 1100);
    expect(requests.single.url.queryParameters['amount'], '100');
  });

  test('errors carry the server message, and unauthorized signs out', () async {
    await creds.setToken('tok');
    var status = 422;
    final api = apiWith(
      (r) => json({
        'error': {'code': status == 401 ? 'unauthorized' : 'insufficient_funds', 'message': 'Nope.'},
      }, status),
    );

    await expectLater(api.wallet(), throwsA(isA<ApiException>().having((e) => e.code, 'code', 'insufficient_funds')));
    expect(creds.signedIn, isTrue);

    status = 401;
    await expectLater(api.wallet(), throwsA(isA<ApiException>().having((e) => e.message, 'message', 'Nope.')));
    expect(creds.signedIn, isFalse);
  });

  test('a dropped connection becomes a friendly network error', () async {
    final api = HttpAvoraApi(
      baseUrl: Uri.parse('https://api.example.test'),
      credentials: creds,
      client: MockClient((_) async => throw http.ClientException('down')),
    );
    await expectLater(
      api.startOtp('08031234567'),
      throwsA(isA<ApiException>().having((e) => e.code, 'code', 'network')),
    );
  });

  test('the device id is made once and kept', () async {
    final store = MemoryKeyValueStore();
    final a = await Credentials.load(store);
    final b = await Credentials.load(store);
    expect(a.deviceId, hasLength(32));
    expect(b.deviceId, a.deviceId);
  });

  test('bills: billers parse and payments send the plan and key', () async {
    await creds.setToken('tok');
    final api = apiWith(
      (r) => switch (r.url.path) {
        '/v1/bills/billers' => json({
          'billers': [
            {
              'id': 'dstv',
              'name': 'DStv',
              'category': 'tv',
              'customer_label': 'Smartcard number',
              'plans': [
                {'code': 'dstv-padi', 'name': 'Padi', 'amount': 440000},
              ],
              'min_amount': 0,
              'max_amount': 0,
            },
          ],
        }),
        _ => json({
          'id': 'p1',
          'wallet_id': 1,
          'biller_id': 'dstv',
          'biller_name': 'DStv',
          'category': 'tv',
          'plan_code': 'dstv-padi',
          'plan_name': 'Padi',
          'customer': '1234567891',
          'customer_name': 'ADA',
          'amount': 440000,
          'status': 'success',
          'created_at': '2026-10-23T10:00:00Z',
          'updated_at': '2026-10-23T10:00:00Z',
        }),
      },
    );
    final b = (await api.billers()).single;
    expect(b.category, BillCategory.tv);
    expect(b.plans.single.amount, 440000);

    final p = await api.payBill(
      billerId: 'dstv',
      planCode: 'dstv-padi',
      customer: '1234567891',
      amount: 440000,
      pin: '135790',
      idempotencyKey: 'k',
    );
    expect(p.status, BillStatus.success);
    expect(requests.last.headers['Idempotency-Key'], 'k');
    expect(jsonDecode(requests.last.body)['plan_code'], 'dstv-padi');

    await api.payBill(
      billerId: 'mtn-airtime',
      customer: '08031234567',
      amount: 10000,
      pin: '135790',
      idempotencyKey: 'k2',
    );
    expect((jsonDecode(requests.last.body) as Map).containsKey('plan_code'), isFalse);
  });

  test('security calls: device name on sign-in, KYC, notifications, devices', () async {
    final api = HttpAvoraApi(
      baseUrl: Uri.parse('https://api.example.test'),
      credentials: creds,
      deviceName: 'Tecno Spark 20',
      client: MockClient((r) async {
        requests.add(r);
        return switch ('${r.method} ${r.url.path}') {
          'POST /v1/auth/verify' => json({'token': 'tok', 'user_id': 1, 'wallet_id': 7}),
          'POST /v1/me/kyc' => json({
            'tier': 2,
            'bvn_verified': true,
            'nin_verified': false,
            'limits': {},
            'tiers': [
              {'tier': 1, 'daily_send': 5000000, 'max_balance': 30000000, 'needs': 'Phone number'},
              {'tier': 2, 'daily_send': 20000000, 'max_balance': 50000000, 'needs': 'BVN or NIN'},
            ],
          }),
          'POST /v1/me/kyc/bvn/consent' || 'POST /v1/me/kyc/bvn/consent/9/send' => json({
            'consent_id': 9,
            'contacts': [
              {'mode': 'sms', 'to': '0803***5671'},
            ],
            'sent_to': r.url.path.endsWith('/send') ? '0803***5671' : '',
            'expires_at': '2026-10-23T09:10:00Z',
          }),
          'GET /v1/me/notifications' => json({
            'notifications': [
              {
                'id': 3,
                'kind': 'money_in',
                'title': '₦5,000.00 received',
                'body': 'From ADA OBI',
                'ref': 's1',
                'created_at': '2026-10-23T09:00:00Z',
                'read_at': null,
              },
            ],
            'unread': 1,
          }),
          'GET /v1/me/devices' => json({
            'devices': [
              {
                'id': 1,
                'name': 'Tecno Spark 20',
                'bound_at': '2026-10-01T09:00:00Z',
                'this_phone': true,
                'signed_in': true,
              },
            ],
          }),
          _ => http.Response('', 204),
        };
      }),
    );
    requests = [];

    await api.verify(challengeId: 'c', code: '123456', pin: '135790');
    expect(requests.last.headers['X-Device-Name'], 'Tecno Spark 20');

    final k = await api.verifyKyc(kind: 'bvn', number: '22212345671');
    expect(jsonDecode(requests.last.body), {
      'type': 'bvn',
      'number': '22212345671',
      'date_of_birth': '',
      'consent': true,
    });
    expect(k.limits.dailySend, 20000000);

    final a = await api.startBvnConsent(number: '22212345671', dateOfBirth: '1994-03-14');
    expect(jsonDecode(requests.last.body), {'number': '22212345671', 'date_of_birth': '1994-03-14', 'consent': true});
    expect(a.contacts.single.to, '0803***5671');
    expect((await api.sendBvnCode(a.id, 'sms')).sentTo, '0803***5671');
    expect(jsonDecode(requests.last.body), {'mode': 'sms'});
    await api.verifyKyc(kind: 'bvn', number: '22212345671', dateOfBirth: '1994-03-14', consentId: 9, code: '123456');
    expect(jsonDecode(requests.last.body), {
      'type': 'bvn',
      'number': '22212345671',
      'date_of_birth': '1994-03-14',
      'consent': true,
      'consent_id': 9,
      'code': '123456',
    });

    final (items, unread) = await api.notifications();
    expect(items.single.read, isFalse);
    expect(unread, 1);
    await api.markNotificationsRead();
    expect(requests.last.url.path, '/v1/me/notifications/read');

    expect((await api.devices()).single.thisPhone, isTrue);
    await api.removeDevice(4);
    expect('${requests.last.method} ${requests.last.url.path}', 'DELETE /v1/me/devices/4');

    await api.changePin(oldPin: '135790', newPin: '246810');
    expect(jsonDecode(requests.last.body), {'old_pin': '135790', 'new_pin': '246810'});
  });

  test('Avora tags: profile, find and send carry the PIN and key', () async {
    await creds.setToken('tok');
    final api = apiWith(
      (r) => switch ('${r.method} ${r.url.path}') {
        'GET /v1/me/profile' || 'PATCH /v1/me/profile' => json({
          'name': 'Ada Obi',
          'tag': 'ada',
          'phone': '08031234567',
          'account_number': '7012345678',
        }),
        'GET /v1/p2p/find' => json({'tag': 'tolu', 'name': 'Tolu Adeyemi', 'phone': '0801 *** 0001'}),
        _ => json({
          'id': 'p1',
          'direction': 'out',
          'amount': 120000,
          'note': 'Suya',
          'other': {'tag': 'tolu', 'name': 'Tolu Adeyemi', 'phone': '0801 *** 0001'},
          'created_at': '2026-10-23T12:00:00Z',
        }),
      },
    );

    expect((await api.updateProfile(tag: 'ada')).tag, 'ada');
    expect(jsonDecode(requests.last.body), {'name': '', 'tag': 'ada'});
    expect((await api.findPerson('@tolu')).handle, '@tolu');
    expect(requests.last.url.queryParameters['q'], '@tolu');
    final t = await api.sendToAvora(to: '@tolu', amount: 120000, note: 'Suya', pin: '135790', idempotencyKey: 'k1');
    expect((t.outgoing, t.other.name), (true, 'Tolu Adeyemi'));
    expect(requests.last.headers['Idempotency-Key'], 'k1');
    expect(jsonDecode(requests.last.body), {'to': '@tolu', 'amount': 120000, 'note': 'Suya', 'pin': '135790'});
    expect((await api.p2pTransfer('p1')).id, 'p1');
    expect(requests.last.url.path, '/v1/p2p/p1');
  });

  test('insights and budgets', () async {
    await creds.setToken('tok');
    final api = apiWith(
      (r) => switch (r.url.path) {
        '/v1/me/insights' => json({
          'month': '2026-09',
          'money_in': 100,
          'money_out': 60,
          'saved': 10,
          'cashback': 2,
          'previous_out': 80,
          'budget': 100,
          'categories': [
            {'category': 'data', 'amount': 60, 'count': 2, 'budget': 50},
          ],
          'days': [0, 60],
        }),
        _ => json({
          'budgets': {'data': 50, 'all': 100},
        }),
      },
    );
    final i = await api.insights(month: DateTime(2026, 9));
    expect(requests.last.url.queryParameters['month'], '2026-09');
    expect((i.month, i.moneyOut, i.budgetFor('data'), i.budgetFor(allSpending)), (DateTime(2026, 9), 60, 50, 100));
    await api.insights();
    expect(requests.last.url.hasQuery, isFalse);
    expect(await api.setBudget('data', 50), {'data': 50, 'all': 100});
    expect('${requests.last.method} ${requests.last.url.path}', 'PUT /v1/me/budgets/data');
    expect(jsonDecode(requests.last.body), {'amount': 50});
  });

  test('cards and round-ups', () async {
    await creds.setToken('tok');
    final card = {
      'id': 'c1',
      'name': 'Netflix',
      'brand': 'Verve',
      'last4': '1234',
      'expiry': '10/29',
      'status': 'frozen',
      'monthly_limit': 500000,
      'spent_this_month': 440000,
    };
    final api = apiWith(
      (r) => switch (r.url.path) {
        '/v1/cards' => json({
          'cards': [card],
          'max': 3,
          'sandbox': true,
        }),
        '/v1/cards/c1/details' => json({
          'number': '5061990000001234',
          'expiry': '10/29',
          'cvv': '123',
          'name_on_card': 'ADA OBI',
        }),
        '/v1/cards/c1/payments' => json({'payments': []}),
        '/v1/sandbox/cards/c1/charge' => json({
          'id': 'p1',
          'card_id': 'c1',
          'merchant': 'Bolt',
          'amount': 100,
          'status': 'declined',
          'decline_reason': 'card frozen',
          'created_at': '2026-10-23T12:00:00Z',
        }),
        '/v1/me/roundup' => json({'pot_id': 'pot', 'step': 10000}),
        _ => json(card),
      },
    );
    final list = await api.cards();
    expect((list.cards.single.frozen, list.max, list.sandbox), (true, 3, true));
    expect((await api.cardDetails('c1', '135790')).grouped, '5061 9900 0000 1234');
    expect(jsonDecode(requests.last.body), {'pin': '135790'});
    await api.freezeCard('c1', false);
    expect(jsonDecode(requests.last.body), {'frozen': false});
    final p = await api.testCardPayment('c1', merchant: 'Bolt', amount: 100, key: 'k');
    expect((p.approved, requests.last.headers['Idempotency-Key']), (false, 'k'));
    final r = await api.setRoundUp(potId: 'pot', step: 10000);
    expect((r.on, r.extraFor(245000)), (true, 5000));
    expect('${requests.last.method} ${requests.last.url.path}', 'PUT /v1/me/roundup');
  });

  test('schedules and splits send what the server expects and parse what it returns', () async {
    await creds.setToken('tok');
    final schedule = {
      'id': 's1',
      'kind': 'transfer',
      'name': 'Rent',
      'amount': 15000000,
      'frequency': 'monthly',
      'starts_at': '2026-11-01T08:00:00Z',
      'next_run': '2026-11-01T08:00:00Z',
      'runs': 0,
      'status': 'active',
      'target': {'bank_code': '058', 'account_number': '0123456781', 'account_name': 'ADA OBI'},
      'last_run_at': null,
      'last_ok': null,
      'last_message': '',
      'created_at': '2026-10-23T12:00:00Z',
    };
    final split = {
      'id': 'sp1',
      'title': 'Dinner',
      'total': 900000,
      'creator': 'Tolu (@tolu)',
      'mine': false,
      'shares': [
        {'name': 'Ada', 'tag': 'ada', 'amount': 300000, 'status': 'pending', 'you': true},
        {'name': 'Chidi', 'tag': 'chidi', 'amount': 300000, 'status': 'paid', 'you': false},
      ],
      'collected': 300000,
      'created_at': '2026-10-23T12:00:00Z',
    };
    final api = apiWith(
      (r) => switch (r.url.path) {
        '/v1/schedules' when r.method == 'GET' => json({
          'schedules': [schedule],
          'sandbox': true,
        }),
        '/v1/schedules/s1' => http.Response('', 204),
        '/v1/splits' when r.method == 'GET' => json({
          'splits': [split],
        }),
        final p when p.startsWith('/v1/splits') => json(split),
        _ => json(schedule),
      },
    );
    final list = await api.schedules();
    expect(
      (list.sandbox, list.schedules.single.frequency, list.schedules.single.lastOk),
      (true, Frequency.monthly, null),
    );
    await api.createSchedule(
      kind: ScheduleKind.transfer,
      name: 'Rent',
      amount: 15000000,
      frequency: Frequency.monthly,
      startsAt: DateTime.utc(2026, 11, 1, 8),
      target: const ScheduleTarget(bankCode: '058', accountNumber: '0123456781'),
      pin: '135790',
    );
    expect(jsonDecode(requests.last.body), {
      'kind': 'transfer',
      'name': 'Rent',
      'amount': 15000000,
      'frequency': 'monthly',
      'starts_at': '2026-11-01T08:00:00.000Z',
      'target': {'bank_code': '058', 'account_number': '0123456781'},
      'pin': '135790',
    });
    await api.cancelSchedule('s1');
    expect(requests.last.method, 'DELETE');

    final sp = (await api.splits()).single;
    expect((sp.awaitingMe, sp.asked, sp.pendingCount), (true, 600000, 1));
    await api.createSplit(title: 'Dinner', total: 900000, people: [('@chidi', 300000)]);
    expect(jsonDecode(requests.last.body), {
      'title': 'Dinner',
      'total': 900000,
      'people': [
        {'to': '@chidi', 'amount': 300000},
      ],
    });
    await api.paySplit('sp1', '135790');
    expect('${requests.last.method} ${requests.last.url.path}', 'POST /v1/splits/sp1/pay');
  });

  test('freeze, a period statement and a problem report use the right routes', () async {
    final api = apiWith(
      (r) => switch ((r.method, r.url.path)) {
        ('POST', '/v1/me/freeze') => json({'frozen': true, 'frozen_at': '2026-11-27T10:00:00Z'}),
        ('GET', '/v1/me/freeze') => json({'frozen': true, 'frozen_at': '2026-11-27T10:00:00Z'}),
        ('POST', '/v1/me/unfreeze') => json({'frozen': false, 'frozen_at': null}),
        ('GET', '/v1/me/statement/period') => json({
          'account_name': 'Ada',
          'account_number': '9012345678',
          'from': '2026-10-01',
          'to': '2026-10-31',
          'opening_balance': 1000,
          'money_in': 500,
          'money_out': 200,
          'closing_balance': 1300,
          'truncated': false,
          'lines': [
            {
              'kind': 'inbound_credit',
              'description': 'From TUNDE',
              'ref': 'S1',
              'amount': 500,
              'at': '2026-10-02T09:00:00Z',
            },
          ],
        }),
        ('POST', '/v1/disputes') => json({
          'id': 'd1',
          'ref': 't1',
          'kind': 'transfer_hold',
          'description': 'Transfer to ADA',
          'amount': -500,
          'reason': 'not_received',
          'details': '',
          'status': 'open',
          'answer': '',
          'created_at': '2026-11-27T10:00:00Z',
          'closed_at': null,
        }),
        _ => json({}, 404),
      },
    );
    await api.freeze();
    expect(await api.frozen(), isTrue);
    await api.unfreeze('135790');
    expect(jsonDecode(requests.last.body), {'pin': '135790'});

    final s = await api.periodStatement(from: DateTime(2026, 10, 1), to: DateTime(2026, 10, 31));
    expect(requests.last.url.queryParameters, {'from': '2026-10-01', 'to': '2026-10-31'});
    expect((s.openingBalance, s.closingBalance, s.lines.single.ref), (1000, 1300, 'S1'));

    final d = await api.reportProblem(ref: 't1', reason: ProblemReason.notReceived);
    expect(jsonDecode(requests.last.body), {'ref': 't1', 'reason': 'not_received', 'details': ''});
    expect((d.status, d.reason), (ProblemStatus.open, ProblemReason.notReceived));
  });
}
