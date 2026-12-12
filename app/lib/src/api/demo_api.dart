import 'dart:async';
import 'dart:math';

import '../credentials.dart';
import '../ids.dart';
import '../money.dart';
import 'api.dart';
import 'bill_catalog.dart';
import 'help_catalog.dart';
import 'models.dart';

/// An in-memory stand-in for the backend, so the app can be tried with no
/// server and no real money. It follows the backend's sandbox rules:
///
/// * the sign-in code is always 000000;
/// * new customers get a ₦50,000 demo credit;
/// * account numbers ending in 8 are not found, 0 are declined and refunded,
///   9 stay with the bank for a few seconds, and anything else is delivered;
/// * 5 free transfers a month, then ₦10 each;
/// * bills: meter or smartcard numbers ending in 8 are not found, and a
///   phone, meter or smartcard ending in 0 fails and is refunded;
/// * KYC: any 11-digit BVN or NIN is accepted except ones ending in 0, and
///   the tiers' daily limits apply as on the server. A BVN needs the
///   approval code [bvnCode] first, unless [bvnNeedsCode] is turned off.
class DemoAvoraApi implements AvoraApi {
  DemoAvoraApi({required this.credentials, DateTime Function()? clock, this.pendingFor = const Duration(seconds: 6)})
    : _now = clock ?? DateTime.now {
    // A few people to find and pay by @tag in the demo.
    for (final (phone, name, tag) in demoPeople) {
      final u = _DemoUser(_users.length + 1, '90${phone.substring(phone.length - 8)}', '135790')
        ..phone = phone
        ..name = name
        ..tag = tag;
      _users[phone] = u;
    }
  }

  /// Demo customers anyone can send to.
  static const demoPeople = [
    ('08011110001', 'Tolu Adeyemi', 'tolu'),
    ('08011110002', 'Chidi Okafor', 'chidi'),
    ('08011110003', 'Amina Bello', 'amina'),
  ];

  static const code = '000000';

  /// The BVN approval code the demo's "NIBSS" always sends.
  static const bvnCode = '123456';

  /// Whether a BVN goes through the approval code step, as it does on the
  /// server.
  bool bvnNeedsCode = true;
  final _bvnConsents = <int, _DemoBvnConsent>{};
  static const welcomeCredit = 5000000;
  static const freeTransfers = 5;
  static const feeAfterFree = 1000;

  final Credentials credentials;
  final DateTime Function() _now;
  final Duration pendingFor;

  final _challenges = <String, String>{}; // challenge id -> phone
  final _users = <String, _DemoUser>{}; // phone -> user
  final _tokens = <String, _DemoUser>{};

  @override
  bool get isDemo => true;

  _DemoUser get _me {
    final u = _tokens[credentials.token];
    if (u == null) throw ApiException('unauthorized', 'Please sign in again.', status: 401);
    return u;
  }

  @override
  Future<String> startOtp(String phone) async {
    final id = randomId();
    _challenges[id] = phone;
    return id;
  }

  @override
  Future<Session> verify({required String challengeId, required String code, required String pin}) async {
    final phone = _challenges[challengeId];
    if (phone == null || code != DemoAvoraApi.code) {
      throw ApiException('invalid_code', 'That code is wrong or has expired.', status: 401);
    }
    if (!RegExp(r'^\d{6}$').hasMatch(pin)) {
      throw ApiException('invalid_request', 'PIN must be 6 digits.', status: 400);
    }
    final known = _users[phone];
    if (known != null && known.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    _challenges.remove(challengeId);

    final newUser = known == null;
    if (newUser) {
      final u = _DemoUser(_users.length + 1, '90${phone.substring(phone.length - 8)}', pin)..phone = phone;
      u.lines.add(
        StatementLine(
          kind: 'inbound_credit',
          description: 'Welcome credit (demo money)',
          ref: '',
          amount: welcomeCredit,
          at: _now(),
        ),
      );
      u.balance = welcomeCredit;
      u.devices.add(Device(id: 1, name: 'This phone', boundAt: _now(), thisPhone: true, signedIn: true));
      _notify(
        u,
        'account',
        'Welcome to Avora',
        'We added ${formatNaira(welcomeCredit)} of demo money so you can try things out.',
      );
      _users[phone] = u;
      _askNewcomer(u);
    }
    final token = randomId();
    _tokens[token] = _users[phone]!;
    await credentials.setToken(token);
    return Session(token: token, walletId: _users[phone]!.id, newUser: newUser, newDevice: newUser);
  }

  @override
  Future<Wallet> wallet() async {
    final u = _me;
    _nightly(u);
    return Wallet(id: u.id, accountNumber: u.accountNumber, balance: u.balance);
  }

  @override
  Future<List<StatementLine>> statement() async {
    final u = _me;
    for (final t in u.transfers.values) {
      _settle(u, t);
    }
    return u.lines.reversed.toList();
  }

  @override
  Future<String> nameEnquiry({required String bankCode, required String accountNumber}) async {
    _me;
    if (!RegExp(r'^\d{10}$').hasMatch(accountNumber) || accountNumber.endsWith('8')) {
      throw ApiException('account_not_found', 'No account found with that number at that bank.', status: 404);
    }
    return 'DEMO USER ${accountNumber.substring(6)}';
  }

  @override
  Future<Quote> quote(int amount) async {
    if (amount <= 0) throw ApiException('invalid_request', 'Amount must be more than zero.', status: 400);
    final left = freeTransfers - _usedThisMonth(_me);
    final fee = left > 0 ? 0 : feeAfterFree;
    return Quote(amount: amount, fee: fee, total: amount + fee, freeTransfersLeft: left > 0 ? left : 0);
  }

  int _usedThisMonth(_DemoUser u) {
    final now = _now();
    return u.transfers.values.where((t) => t.createdAt.year == now.year && t.createdAt.month == now.month).length;
  }

  @override
  Future<Transfer> send({
    required String bankCode,
    required String accountNumber,
    required int amount,
    required String narration,
    required String pin,
    required String idempotencyKey,
  }) async {
    final u = _me;
    final existing = u.byKey[idempotencyKey];
    if (existing != null) return transfer(existing);
    if (u.pin != pin) {
      throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    }
    final name = await nameEnquiry(bankCode: bankCode, accountNumber: accountNumber);
    final q = await quote(amount);
    _checkLimit(u, amount);
    if (q.total > u.balance) {
      throw ApiException('insufficient_funds', 'Your balance is too low for this transfer and its fee.', status: 422);
    }

    final id = randomId();
    final t = Transfer(
      id: id,
      bankCode: bankCode,
      accountNumber: accountNumber,
      accountName: name,
      narration: narration,
      amount: amount,
      fee: q.fee,
      status: TransferStatus.sent,
      sessionId: '',
      failureReason: '',
      createdAt: _now(),
    );
    u.balance -= q.total;
    u.lines.add(
      StatementLine(
        kind: 'transfer_hold',
        description: 'Transfer to $name ($accountNumber)',
        ref: id,
        amount: -q.total,
        at: t.createdAt,
      ),
    );
    u.transfers[id] = t;
    u.byKey[idempotencyKey] = id;
    _afterSpend(u, id, amount);
    return transfer(id);
  }

  /// Moves a sent transfer to its final state once the sandbox rule says so.
  Transfer _settle(_DemoUser u, Transfer t) {
    if (t.status != TransferStatus.sent) return t;
    final last = t.accountNumber[9];
    if (last == '9' && _now().difference(t.createdAt) < pendingFor) return t;

    final declined = last == '0';
    final done = Transfer(
      id: t.id,
      bankCode: t.bankCode,
      accountNumber: t.accountNumber,
      accountName: t.accountName,
      narration: t.narration,
      amount: t.amount,
      fee: t.fee,
      status: declined ? TransferStatus.refunded : TransferStatus.delivered,
      sessionId: 'DEMO${t.id.substring(0, 12).toUpperCase()}',
      failureReason: declined ? 'beneficiary bank declined' : '',
      createdAt: t.createdAt,
    );
    u.transfers[t.id] = done;
    if (declined) {
      _notify(
        u,
        'transfer',
        'Transfer refunded',
        "Your transfer to ${t.accountName} didn't go through. ${formatNaira(t.amount + t.fee)} is back in your wallet.",
        t.id,
      );
    } else {
      _notify(u, 'transfer', 'Transfer delivered', '${formatNaira(t.amount)} reached ${t.accountName}.', t.id);
    }
    if (declined) {
      u.balance += t.amount + t.fee;
      u.lines.add(
        StatementLine(
          kind: 'transfer_refund',
          description: 'Refund: transfer to ${t.accountName} did not go through',
          ref: t.id,
          amount: t.amount + t.fee,
          at: _now(),
        ),
      );
    }
    return done;
  }

  @override
  Future<Transfer> transfer(String id) async {
    final u = _me;
    final t = u.transfers[id];
    if (t == null) throw ApiException('not_found', 'Not found.', status: 404);
    return _settle(u, t);
  }

  final _billers = demoBillers();

  Biller _biller(String id) => _billers.firstWhere(
    (b) => b.id == id,
    orElse: () => throw ApiException('invalid_request', 'Unknown biller.', status: 400),
  );

  @override
  Future<List<Biller>> billers() async {
    _me;
    return _billers;
  }

  @override
  Future<String> validateBillCustomer({required String billerId, required String customer}) async {
    _me;
    final b = _biller(billerId);
    final ok = b.textId ? RegExp(r'^[A-Za-z0-9]{4,20}$').hasMatch(customer) : RegExp(r'^\d{10,13}$').hasMatch(customer);
    if (!ok || (b.needsLookup && customer.endsWith('8'))) {
      throw ApiException('customer_not_found', 'We could not find that ${b.customerLabel.toLowerCase()}.', status: 404);
    }
    return b.needsLookup ? 'DEMO CUSTOMER ${customer.substring(customer.length - 4)}' : '';
  }

  @override
  Future<BillPayment> payBill({
    required String billerId,
    String? planCode,
    required String customer,
    required int amount,
    required String pin,
    required String idempotencyKey,
    String? voucherId,
  }) async {
    final u = _me;
    final existing = u.billsByKey[idempotencyKey];
    if (existing != null) return u.bills[existing]!;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);

    final b = _biller(billerId);
    BillPlan? plan;
    if (b.hasPlans) {
      plan = b.plans.firstWhere(
        (p) => p.code == planCode,
        orElse: () => throw ApiException('invalid_request', 'Choose a plan.', status: 400),
      );
      amount = plan.amount;
    } else if (amount < b.minAmount || amount > b.maxAmount) {
      throw ApiException('invalid_request', 'Amount must be between the minimum and maximum.', status: 400);
    }
    final name = await validateBillCustomer(billerId: billerId, customer: customer);
    _checkLimit(u, amount);
    final voucher = voucherId == null ? null : _voucher(u, voucherId, b.category, amount);
    final off = voucher?.off(amount) ?? 0;
    if (amount - off > u.balance) {
      throw ApiException('insufficient_funds', 'Your balance is too low for this payment.', status: 422);
    }

    final id = randomId();
    final failed = customer.endsWith('0');
    final what = billDescription(b, plan?.name ?? '', customer);
    final cashback = failed ? 0 : b.cashback(amount);
    final pay = BillPayment(
      id: id,
      billerId: b.id,
      billerName: b.name,
      category: b.category,
      planName: plan?.name ?? '',
      customer: customer,
      customerName: name,
      amount: amount,
      cashback: cashback,
      voucherAmount: off,
      status: failed ? BillStatus.refunded : BillStatus.success,
      token: failed
          ? ''
          : switch (b.category) {
              BillCategory.electricity => _token(),
              BillCategory.education => _token(12),
              _ => '',
            },
      reference: 'DEMOBILL${id.substring(0, 10).toUpperCase()}',
      failureReason: failed ? 'biller declined' : '',
      createdAt: _now(),
    );
    u.balance -= amount - off;
    if (voucher != null) u.vouchers.remove(voucher);
    u.lines.add(
      StatementLine(kind: 'bill_payment', description: what, ref: id, amount: -(amount - off), at: pay.createdAt),
    );
    if (cashback > 0) {
      u.balance += cashback;
      u.lines.add(
        StatementLine(kind: 'cashback', description: 'Cashback: $what', ref: id, amount: cashback, at: _now()),
      );
    }
    if (failed) {
      _notify(
        u,
        'bill',
        'Payment refunded',
        "$what didn't go through. ${formatNaira(amount - off)} is back in your wallet"
            "${voucher != null ? ', and your voucher is back too' : ''}.",
        id,
      );
      u.balance += amount - off;
      if (voucher != null) u.vouchers.add(voucher);
      u.lines.add(
        StatementLine(kind: 'bill_refund', description: 'Refund: $what', ref: id, amount: amount - off, at: _now()),
      );
    }
    u.bills[id] = pay;
    u.billsByKey[idempotencyKey] = id;
    if (!failed) _afterSpend(u, id, amount);
    return pay;
  }

  String _token([int n = 20]) {
    final digits = randomId().codeUnits.map((c) => c % 10).take(n).join();
    return [for (var i = 0; i < n; i += 4) digits.substring(i, i + 4)].join('-');
  }

  @override
  Future<BillPayment> billPayment(String id) async {
    final p = _me.bills[id];
    if (p == null) throw ApiException('not_found', 'Not found.', status: 404);
    return p;
  }

  final rates = SavingsRates(
    goalBps: 800,
    terms: [
      SavingsTerm(days: 30, rateBps: 1000),
      SavingsTerm(days: 90, rateBps: 1200),
      SavingsTerm(days: 180, rateBps: 1400),
      SavingsTerm(days: 365, rateBps: 1600),
    ],
  );

  @override
  Future<(List<SavingsPot>, SavingsRates)> savings() async {
    final u = _me;
    _nightly(u);
    final pots = u.pots.values.toList()
      ..sort((a, b) => a.open == b.open ? b.createdAt.compareTo(a.createdAt) : (a.open ? -1 : 1));
    return (pots, rates);
  }

  void _move(_DemoUser u, int fromWallet, String kind, String description, String ref) {
    if (fromWallet > 0 && fromWallet > u.balance) {
      throw ApiException('insufficient_funds', 'Your balance is too low for this.', status: 422);
    }
    u.balance -= fromWallet;
    u.lines.add(StatementLine(kind: kind, description: description, ref: ref, amount: -fromWallet, at: _now()));
  }

  /// Like the backend's nightly job: the evening auto-save sweep, then a
  /// day's profit on goal pots for each day that has ended since the last
  /// run.
  void _nightly(_DemoUser u) {
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final a = u.autoSave;
    final pot = u.pots[a.potId];
    if (a.on && pot != null && pot.open && now.hour >= 21 && u.sweptOn != today) {
      final amount = u.balance - a.keep;
      if (amount >= AutoSave.minSweep) {
        u.sweptOn = today;
        _move(u, amount, 'savings_deposit', 'Auto-saved to ${pot.name}', pot.id);
        u.pots[pot.id] = _pot(pot, balance: pot.balance + amount);
        _notify(u, 'savings', 'Auto-saved ${formatNaira(amount)}', 'Moved to ${pot.name}. It earns profit every day.');
      }
    }
    var day = u.profitDay ?? today;
    while (day.isBefore(today)) {
      for (final p in u.pots.values.toList()) {
        if (!p.open || p.kind != PotKind.goal || p.balance <= 0) continue;
        final share = p.balance * rates.goalBps ~/ 10000 ~/ 365;
        u.pots[p.id] = _pot(p, balance: p.balance + share, profit: p.profitEarned + share, lastDay: share);
      }
      day = DateTime(day.year, day.month, day.day + 1);
    }
    u.profitDay = today;
  }

  @override
  Future<AutoSave> autoSave() async => _me.autoSave;

  @override
  Future<AutoSave> setAutoSave({required String potId, required int keep}) async {
    final u = _me;
    if (potId.isEmpty) return u.autoSave = const AutoSave();
    final p = u.pots[potId];
    if (p == null || !p.open) throw ApiException('not_found', 'Not found.', status: 404);
    if (p.kind != PotKind.goal) {
      throw ApiException('invalid_request', 'Auto-save goes into a goal pot, not a locked plan.', status: 400);
    }
    if (keep < 0) throw ApiException('invalid_request', 'The amount to keep must be ₦0 or more.', status: 400);
    return u.autoSave = AutoSave(potId: potId, keep: keep);
  }

  SavingsPot _pot(SavingsPot p, {int? balance, int? profit, bool? open, int? lastDay}) => SavingsPot(
    id: p.id,
    kind: p.kind,
    name: p.name,
    target: p.target,
    lockDays: p.lockDays,
    maturesAt: p.maturesAt,
    balance: balance ?? p.balance,
    profitEarned: profit ?? p.profitEarned,
    expectedRateBps: p.expectedRateBps,
    open: open ?? p.open,
    createdAt: p.createdAt,
    profitLastDay: lastDay ?? p.profitLastDay,
  );

  @override
  Future<SavingsPot> createPot({
    required PotKind kind,
    required String name,
    int target = 0,
    int lockDays = 0,
    int amount = 0,
    required String idempotencyKey,
  }) async {
    final u = _me;
    final existing = u.potsByKey[idempotencyKey];
    if (existing != null) return u.pots[existing]!;
    name = name.trim();
    if (name.isEmpty || name.length > 40) {
      throw ApiException('invalid_request', 'Give it a name of up to 40 characters.', status: 400);
    }
    int rate = rates.goalBps;
    if (kind == PotKind.locked) {
      final term = rates.terms.where((t) => t.days == lockDays);
      if (term.isEmpty) throw ApiException('invalid_request', 'Choose one of the offered terms.', status: 400);
      if (amount < 100000) throw ApiException('invalid_request', 'A locked plan starts at ₦1,000.', status: 400);
      rate = term.first.rateBps;
    }
    final id = randomId();
    if (amount > 0) _move(u, amount, 'savings_deposit', 'Saved to $name', id);
    final now = _now();
    final pot = SavingsPot(
      id: id,
      kind: kind,
      name: name,
      target: kind == PotKind.goal ? target : 0,
      lockDays: kind == PotKind.locked ? lockDays : 0,
      maturesAt: kind == PotKind.locked ? now.add(Duration(days: lockDays)) : null,
      balance: amount,
      profitEarned: 0,
      expectedRateBps: rate,
      open: true,
      createdAt: now,
    );
    u.pots[id] = pot;
    u.potsByKey[idempotencyKey] = id;
    return pot;
  }

  SavingsPot _ownPot(_DemoUser u, String id) {
    final p = u.pots[id];
    if (p == null) throw ApiException('not_found', 'Not found.', status: 404);
    if (!p.open) throw ApiException('savings_closed', 'This savings pot is closed.', status: 409);
    return p;
  }

  @override
  Future<SavingsPot> depositToPot(String id, int amount, {required String idempotencyKey}) async {
    final u = _me;
    if (!u.potMoves.add(idempotencyKey)) return u.pots[id]!;
    final p = _ownPot(u, id);
    if (p.kind == PotKind.locked) {
      throw ApiException('savings_locked', 'Start a new plan to lock more money.', status: 409);
    }
    if (amount <= 0) throw ApiException('invalid_request', 'Amount must be more than zero.', status: 400);
    try {
      _move(u, amount, 'savings_deposit', 'Saved to ${p.name}', id);
    } catch (_) {
      u.potMoves.remove(idempotencyKey);
      rethrow;
    }
    return u.pots[id] = _pot(p, balance: p.balance + amount);
  }

  @override
  Future<SavingsPot> withdrawFromPot(
    String id, {
    int amount = 0,
    bool breakEarly = false,
    required String idempotencyKey,
  }) async {
    final u = _me;
    if (u.potMoves.contains(idempotencyKey)) return u.pots[id]!;
    final p = _ownPot(u, id);
    var forfeit = 0;
    if (p.kind == PotKind.goal) {
      if (amount <= 0) throw ApiException('invalid_request', 'Amount must be more than zero.', status: 400);
      if (amount > p.balance) {
        throw ApiException('insufficient_funds', 'That is more than this pot holds.', status: 422);
      }
    } else {
      final early = !p.isMatured(_now());
      if (early && !breakEarly) {
        throw ApiException(
          'savings_locked',
          "This plan is locked until it matures. You can break it early, but you'll give back its profit share.",
          status: 409,
        );
      }
      amount = p.balance;
      if (early) forfeit = p.profitEarned;
    }
    u.potMoves.add(idempotencyKey);
    _move(
      u,
      -(amount - forfeit),
      'savings_withdraw',
      forfeit > 0 ? 'From ${p.name} (broken early, profit share returned)' : 'From ${p.name}',
      id,
    );
    return u.pots[id] = _pot(
      p,
      balance: p.balance - amount,
      profit: p.profitEarned - forfeit,
      open: p.kind == PotKind.goal,
    );
  }

  /// Demo only: shares a month of profit at the expected rates, so the
  /// savings screens can be tried.
  void shareDemoProfit() {
    final u = _me;
    for (final p in u.pots.values.toList()) {
      if (!p.open || p.balance <= 0) continue;
      final share = p.balance * p.expectedRateBps ~/ 10000 ~/ 12;
      // Goal pots also earn daily; this button stands in for a month of it.
      u.pots[p.id] = _pot(p, balance: p.balance + share, profit: p.profitEarned + share);
    }
  }

  void _notify(_DemoUser u, String kind, String title, String body, [String ref = '']) => u.notifications.add(
    AppNotification(
      id: u.notifications.length + 1,
      kind: kind,
      title: title,
      body: body,
      ref: ref,
      createdAt: _now(),
      read: false,
    ),
  );

  static final tiers = [
    KycTier(tier: 1, dailySend: 5000000, maxBalance: 30000000, needs: 'Phone number'),
    KycTier(tier: 2, dailySend: 20000000, maxBalance: 50000000, needs: 'BVN or NIN'),
    KycTier(tier: 3, dailySend: 500000000, maxBalance: 0, needs: 'BVN and NIN'),
  ];

  int _tier(_DemoUser u) => u.review != 'clear' ? 1 : (u.bvn && u.nin ? 3 : (u.bvn || u.nin ? 2 : 1));

  /// Transfers and bills since midnight count against the tier's daily limit.
  void _checkLimit(_DemoUser u, int amount) {
    if (u.frozen) {
      throw ApiException(
        'account_frozen',
        'Your account is frozen, so no money can leave it. Unfreeze it with your PIN under Me → Security.',
        status: 403,
      );
    }
    final now = _now();
    final midnight = DateTime(now.year, now.month, now.day);
    final today =
        u.transfers.values
            .where((t) => !t.createdAt.isBefore(midnight) && t.status != TransferStatus.refunded)
            .fold<int>(0, (a, t) => a + t.amount) +
        u.bills.values
            .where((b) => !b.createdAt.isBefore(midnight) && b.status != BillStatus.refunded)
            .fold<int>(0, (a, b) => a + b.amount) +
        u.p2p.values.where((t) => t.outgoing && !t.createdAt.isBefore(midnight)).fold<int>(0, (a, t) => a + t.amount);
    final tier = _tier(u);
    final limit = tiers[tier - 1].dailySend;
    if (today + amount > limit) {
      var msg =
          'Tier $tier accounts can send up to ${formatNaira(limit)} a day, and you have '
          '${formatNaira(max(0, limit - today))} left today.';
      if (tier < 3) msg += ' Verify your BVN or NIN under Me → Limits to raise it.';
      throw ApiException('daily_limit', msg, status: 403);
    }
  }

  @override
  Future<void> changePin({required String oldPin, required String newPin}) async {
    final u = _me;
    if (u.pin != oldPin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    if (!RegExp(r'^\d{6}$').hasMatch(newPin)) {
      throw ApiException('invalid_request', 'PIN must be 6 digits.', status: 400);
    }
    if (newPin == oldPin) {
      throw ApiException('invalid_request', 'Choose a PIN different from your current one.', status: 400);
    }
    u.pin = newPin;
    _notify(
      u,
      'security',
      'PIN changed',
      "Your PIN was changed and your other phones were signed out. If this wasn't you, contact support now.",
    );
  }

  @override
  Future<void> verifyPin(String pin) async {
    if (_me.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
  }

  @override
  Future<List<Device>> devices() async => List.of(_me.devices);

  @override
  Future<void> removeDevice(int id) async {
    final u = _me;
    final d = u.devices.where((d) => d.id == id).firstOrNull;
    if (d == null) throw ApiException('not_found', 'Not found.', status: 404);
    if (d.thisPhone) {
      throw ApiException('this_device', "This is the phone you're using. Sign out instead.", status: 409);
    }
    u.devices.remove(d);
  }

  @override
  Future<KycStatus> kycStatus() async {
    final u = _me;
    return KycStatus(
      tier: _tier(u),
      bvnVerified: u.bvn,
      ninVerified: u.nin,
      tiers: tiers,
      legalName: u.legalName,
      address: u.address,
      addressStatus: u.addressStatus,
      review: u.review,
      bvnNeedsCode: bvnNeedsCode,
    );
  }

  @override
  Future<BvnConsent> startBvnConsent({required String number, required String dateOfBirth, bool consent = true}) async {
    final u = _me;
    if (!RegExp(r'^\d{11}$').hasMatch(number)) {
      throw ApiException('invalid_request', 'BVN must be 11 digits.', status: 400);
    }
    if (!consent) {
      throw ApiException('invalid_request', 'You need to agree to the check first.', status: 400);
    }
    if (u.bvn) throw ApiException('kyc_not_ready', 'Your BVN is already verified.', status: 409);
    if (number.endsWith('0')) {
      throw ApiException(
        'kyc_mismatch',
        "Those details don't match the records. Check the number and your date of birth, and try again.",
        status: 422,
      );
    }
    final c = _DemoBvnConsent(u, number, _now().add(const Duration(minutes: 10)));
    final id = _bvnConsents.length + 1;
    _bvnConsents[id] = c;
    return _consentOut(id, c);
  }

  BvnConsent _consentOut(int id, _DemoBvnConsent c) {
    final last4 = c.number.substring(7);
    final contacts = [
      BvnContact(mode: 'sms', to: '0803***$last4'),
      BvnContact(mode: 'email', to: 'd*****@example.com'),
    ];
    return BvnConsent(
      id: id,
      contacts: contacts,
      expiresAt: c.expires,
      sentTo: contacts.where((x) => x.mode == c.mode).firstOrNull?.to ?? '',
    );
  }

  _DemoBvnConsent _openConsent(int id) {
    final c = _bvnConsents[id];
    if (c == null || c.user != _me || c.used || !_now().isBefore(c.expires)) {
      throw ApiException(
        'kyc_bad_code',
        'That code has expired or was already used. Start again to get a new one.',
        status: 422,
      );
    }
    return c;
  }

  @override
  Future<BvnConsent> sendBvnCode(int consentId, String mode) async {
    final c = _openConsent(consentId);
    if (mode != 'sms' && mode != 'email') {
      throw ApiException('invalid_request', 'Pick where to send the code.', status: 400);
    }
    c.mode = mode;
    return _consentOut(consentId, c);
  }

  /// The demo's ID records: any 11-digit number not ending in 0, held by
  /// the customer's own name, born on whatever date they give first.
  @override
  Future<KycStatus> verifyKyc({
    required String kind,
    required String number,
    String dateOfBirth = '',
    bool consent = true,
    int? consentId,
    String code = '',
  }) async {
    final u = _me;
    if (kind != 'bvn' && kind != 'nin') throw ApiException('invalid_request', 'Choose BVN or NIN.', status: 400);
    if (!RegExp(r'^\d{11}$').hasMatch(number)) {
      throw ApiException('invalid_request', '${kind.toUpperCase()} must be 11 digits.', status: 400);
    }
    if (!consent) {
      throw ApiException('invalid_request', 'You need to agree to the check first.', status: 400);
    }
    if (kind == 'bvn' && bvnNeedsCode && !u.bvn) {
      if (consentId == null) {
        throw ApiException(
          'kyc_code_needed',
          'To check your BVN, we need to send a code to the phone number or email your bank has for it.',
          status: 428,
        );
      }
      final c = _openConsent(consentId);
      if (c.number != number) {
        throw ApiException('invalid_request', 'That approval was for a different BVN.', status: 400);
      }
      if (c.mode.isEmpty) throw ApiException('kyc_not_ready', 'Pick where to send the code first.', status: 409);
      if (code != bvnCode) {
        throw ApiException('kyc_bad_code', 'That code is wrong. Check it and try again.', status: 422);
      }
      c.used = true;
    }
    if (number.endsWith('0') || (u.dob.isNotEmpty && dateOfBirth.isNotEmpty && dateOfBirth != u.dob)) {
      throw ApiException(
        'kyc_mismatch',
        "Those details don't match the records. Check the number and your date of birth, and try again.",
        status: 422,
      );
    }
    if (u.review != 'clear') {
      throw ApiException('kyc_review', "We're checking your details. We'll let you know once we're done.", status: 409);
    }
    // Like the server's sandbox: a first ID ending in 7 matches a watch
    // list, so the account waits for compliance instead of moving up.
    if (u.legalName.isEmpty && number.endsWith('7')) {
      u.legalName = 'Watch Listed';
      u.review = 'review';
      if (kind == 'bvn') {
        u.bvn = true;
      } else {
        u.nin = true;
      }
      _notify(
        u,
        'account',
        "We're checking your details",
        'Thanks for verifying. Our team needs to take a closer look before we raise your limits.',
      );
      return kycStatus();
    }
    if (u.legalName.isEmpty) {
      u.legalName = u.name.isEmpty ? 'Demo Customer' : u.name;
      u.name = u.legalName;
      if (dateOfBirth.isNotEmpty) u.dob = dateOfBirth;
    }
    final before = _tier(u);
    if (kind == 'bvn') {
      u.bvn = true;
    } else {
      u.nin = true;
    }
    final after = _tier(u);
    if (before < 2 && after >= 2) _rewardReferrer(u);
    if (after > before) {
      _notify(
        u,
        'account',
        "You're now on Tier $after",
        'You can now send up to ${formatNaira(tiers[after - 1].dailySend)} a day.',
      );
    }
    return kycStatus();
  }

  @override
  Future<KycStatus> submitAddress(String address) async {
    final u = _me;
    final a = address.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (a.length < 10 || a.length > 200) {
      throw ApiException(
        'invalid_request',
        'Enter your full address: house number, street, town and state.',
        status: 400,
      );
    }
    if (!u.bvn && !u.nin) {
      throw ApiException('kyc_not_ready', 'Verify your BVN or NIN first.', status: 409);
    }
    u.address = a;
    u.addressStatus = 'pending';
    return kycStatus();
  }

  @override
  Future<(List<AppNotification>, int)> notifications() async {
    final u = _me;
    for (final t in u.transfers.values.toList()) {
      _settle(u, t);
    }
    return (u.notifications.reversed.toList(), u.notifications.where((n) => !n.read).length);
  }

  @override
  Future<void> markNotificationsRead() async {
    final u = _me;
    for (var i = 0; i < u.notifications.length; i++) {
      final n = u.notifications[i];
      if (n.read) continue;
      u.notifications[i] = AppNotification(
        id: n.id,
        kind: n.kind,
        title: n.title,
        body: n.body,
        ref: n.ref,
        createdAt: n.createdAt,
        read: true,
      );
    }
  }

  static String _last10(String phone) {
    final d = phone.replaceAll(RegExp(r'\D'), '');
    return d.length >= 10 ? d.substring(d.length - 10) : d;
  }

  static String _mask(String phone) {
    final d = _last10(phone);
    return d.length == 10 ? '0${d.substring(0, 3)} *** ${d.substring(6)}' : '';
  }

  Person _person(_DemoUser u) =>
      Person(tag: u.tag, name: u.name.isEmpty ? 'Avora customer' : u.name, phone: _mask(u.phone));

  static String _who(_DemoUser u) => switch ((u.name, u.tag)) {
    ('', '') => 'an Avora customer',
    ('', final t) => '@$t',
    (final n, '') => n,
    (final n, final t) => '$n (@$t)',
  };

  @override
  Future<Profile> profile() async {
    final u = _me;
    return Profile(name: u.name, tag: u.tag, phone: u.phone, accountNumber: u.accountNumber);
  }

  static const _reserved = {
    'avora',
    'admin',
    'support',
    'help',
    'official',
    'security',
    'tajbank',
    'cbn',
    'agent',
    'staff',
  };

  @override
  Future<Profile> updateProfile({String name = '', String tag = ''}) async {
    final u = _me;
    final n = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    final t = tag.trim().replaceFirst('@', '').toLowerCase();
    if (n.isNotEmpty && (n.length < 2 || n.length > 40)) {
      throw ApiException('invalid_request', 'Name must be 2 to 40 characters.', status: 400);
    }
    if (t.isNotEmpty) {
      if (!RegExp(r'^[a-z][a-z0-9_]{2,19}$').hasMatch(t)) {
        throw ApiException(
          'invalid_request',
          'A tag is 3 to 20 letters, numbers or _, starting with a letter.',
          status: 400,
        );
      }
      if (_reserved.contains(t) || _users.values.any((x) => x != u && x.tag == t)) {
        throw ApiException('tag_taken', 'That tag is taken. Try another.', status: 409);
      }
      u.tag = t;
    }
    if (n.isNotEmpty && u.legalName.isNotEmpty && n != u.name) {
      throw ApiException(
        'name_locked',
        "Your name comes from your verified BVN or NIN, so it can't be changed here.",
        status: 409,
      );
    }
    if (n.isNotEmpty) u.name = n;
    return profile();
  }

  _DemoUser _find(String query) {
    final me = _me;
    final q = query.trim();
    _DemoUser? found;
    if (q.startsWith('@') || (q.isNotEmpty && !RegExp(r'^[+\d]').hasMatch(q))) {
      final t = q.replaceFirst('@', '').toLowerCase();
      found = _users.values.where((x) => x.tag.isNotEmpty && x.tag == t).firstOrNull;
    } else {
      final d = _last10(q);
      if (d.length != 10) throw ApiException('invalid_request', 'Enter an @tag or a phone number.', status: 400);
      found = _users.values.where((x) => _last10(x.phone) == d).firstOrNull;
    }
    if (found == null) {
      throw ApiException('person_not_found', 'No Avora customer has that tag or phone number.', status: 404);
    }
    if (found == me) throw ApiException('self', "That's you. Pick someone else.", status: 400);
    return found;
  }

  @override
  Future<Person> findPerson(String query) async => _person(_find(query));

  @override
  Future<P2PTransfer> sendToAvora({
    required String to,
    required int amount,
    required String note,
    required String pin,
    required String idempotencyKey,
  }) async {
    final u = _me;
    final existing = u.p2pByKey[idempotencyKey];
    if (existing != null) return u.p2p[existing]!;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    if (amount <= 0) throw ApiException('invalid_request', 'Amount must be more than zero.', status: 400);
    _checkLimit(u, amount);
    final other = _find(to);
    if (amount > u.balance) {
      throw ApiException(
        'insufficient_funds',
        'Your balance is too low for this payment, including any fee.',
        status: 422,
      );
    }
    final id = randomId();
    final at = _now();
    final n = note.trim();
    u.balance -= amount;
    other.balance += amount;
    u.lines.add(StatementLine(kind: 'p2p_out', description: 'To ${_who(other)}', ref: id, amount: -amount, at: at));
    other.lines.add(StatementLine(kind: 'p2p_in', description: 'From ${_who(u)}', ref: id, amount: amount, at: at));
    u.p2p[id] = P2PTransfer(id: id, outgoing: true, amount: amount, note: n, other: _person(other), createdAt: at);
    other.p2p[id] = P2PTransfer(id: id, outgoing: false, amount: amount, note: n, other: _person(u), createdAt: at);
    u.p2pByKey[idempotencyKey] = id;
    _notify(other, 'money_in', '${formatNaira(amount)} received', 'From ${_who(u)}${n.isEmpty ? '' : ': $n'}', id);
    _afterSpend(u, id, amount);
    return u.p2p[id]!;
  }

  static const _budgetLabels = {
    allSpending: 'monthly',
    'transfers': 'bank transfers',
    'avora': 'Avora transfers',
    'airtime': 'airtime',
    'data': 'data',
    'electricity': 'electricity',
    'tv': 'TV',
    'internet': 'internet',
    'education': 'exam PINs',
    'betting': 'betting',
    'other': 'other',
  };

  /// The spending category a statement line counts toward, or null if it
  /// isn't spending. Refunds count against the payment they reverse.
  String? _bucket(_DemoUser u, StatementLine l) => switch (l.kind) {
    'transfer_hold' || 'transfer_refund' => 'transfers',
    'bill_payment' || 'bill_refund' => u.bills[l.ref]?.category.name,
    'p2p_out' => 'avora',
    'card_payment' => 'cards',
    'p2p_in' ||
    'savings_deposit' ||
    'savings_withdraw' ||
    'circle_contribution' ||
    'circle_payout' ||
    'cashback' ||
    'reward' ||
    'referral_reward' => null,
    _ => l.amount < 0 ? 'other' : null,
  };

  Insights _insights(_DemoUser u, DateTime month) {
    final start = DateTime(month.year, month.month);
    final end = DateTime(month.year, month.month + 1);
    final prevStart = DateTime(month.year, month.month - 1);
    final days = List.filled(end.subtract(const Duration(days: 1)).day, 0);
    final spent = <String, int>{};
    final counts = <String, int>{};
    var moneyIn = 0, saved = 0, cashback = 0, previous = 0;
    for (final l in u.lines) {
      final b = _bucket(u, l);
      if (!l.at.isBefore(prevStart) && l.at.isBefore(start)) {
        if (b != null) previous -= l.amount;
        continue;
      }
      if (l.at.isBefore(start) || !l.at.isBefore(end)) continue;
      if (b != null) {
        spent[b] = (spent[b] ?? 0) - l.amount;
        if (!l.kind.endsWith('_refund')) counts[b] = (counts[b] ?? 0) + 1;
        days[l.at.day - 1] -= l.amount;
      } else if (l.kind.startsWith('savings_') || l.kind.startsWith('circle_')) {
        saved -= l.amount;
      } else if (l.amount > 0) {
        moneyIn += l.amount;
        if (l.kind == 'cashback') cashback += l.amount;
      }
    }
    final cats = [
      for (final c in spendCategories)
        if (spent.containsKey(c) || u.budgets.containsKey(c))
          SpendCategory(category: c, amount: max(spent[c] ?? 0, 0), count: counts[c] ?? 0, budget: u.budgets[c] ?? 0),
    ]..sort((a, b) => b.amount - a.amount);
    return Insights(
      month: start,
      moneyIn: moneyIn,
      moneyOut: cats.fold(0, (a, c) => a + c.amount),
      saved: saved,
      cashback: cashback,
      previousOut: max(previous, 0),
      budget: u.budgets[allSpending] ?? 0,
      categories: cats,
      days: [for (final d in days) max(d, 0)],
    );
  }

  /// Saves the round-up from a payment, then checks budgets.
  void _afterSpend(_DemoUser u, String ref, int amount) {
    final r = u.roundUp;
    final extra = r.extraFor(amount);
    final pot = u.pots[r.potId];
    if (extra > 0 && pot != null && pot.open && extra <= u.balance) {
      final what = r.step == 0 ? 'Spend & save' : (r.percent > 0 ? 'Round-up and spend & save' : 'Round-up');
      _move(u, extra, 'savings_deposit', '$what to ${pot.name}', pot.id);
      u.pots[pot.id] = _pot(pot, balance: pot.balance + extra);
    }
    _budgetAlerts(u);
  }

  @override
  Future<RoundUp> roundUp() async => _me.roundUp;

  @override
  Future<RoundUp> setRoundUp({required String potId, required int step, int percent = 0}) async {
    final u = _me;
    if (potId.isEmpty) return u.roundUp = const RoundUp(potId: '', step: 10000);
    if (step != 0 && ![1000, 10000, 100000].contains(step)) {
      throw ApiException('invalid_request', 'Round up to ₦10, ₦100 or ₦1,000.', status: 400);
    }
    if (percent < 0 || percent > 10) {
      throw ApiException('invalid_request', 'Save 1% to 10% of each payment.', status: 400);
    }
    if (step == 0 && percent == 0) {
      throw ApiException('invalid_request', 'Choose a round-up, a percentage, or both.', status: 400);
    }
    final p = _ownPot(u, potId);
    if (!p.open || p.kind != PotKind.goal) {
      throw ApiException('invalid_request', 'Round-ups go into an open goal pot.', status: 400);
    }
    return u.roundUp = RoundUp(potId: potId, step: step, percent: percent);
  }

  static const maxCards = 3;

  VirtualCard _card(_DemoUser u, String id) =>
      u.cards[id] ?? (throw ApiException('card_not_found', "We couldn't find that card.", status: 404));

  VirtualCard _withCard(VirtualCard c, {CardStatus? status, int? limit}) {
    final month = DateTime(_now().year, _now().month);
    return VirtualCard(
      id: c.id,
      name: c.name,
      brand: c.brand,
      last4: c.last4,
      expiry: c.expiry,
      status: status ?? c.status,
      monthlyLimit: limit ?? c.monthlyLimit,
      spentThisMonth: (_me.cardPayments[c.id] ?? const [])
          .where((p) => p.approved && !p.createdAt.isBefore(month))
          .fold(0, (a, p) => a + p.amount),
    );
  }

  /// A Luhn-valid test number on a Verve range, and a CVV, from the card id.
  (String, String) _cardNumber(String id) {
    final d = id.codeUnits.map((c) => c % 10).join();
    final partial = '506199${d.substring(0, 9)}';
    var sum = 0;
    for (var i = partial.length - 1; i >= 0; i--) {
      var n = int.parse(partial[i]);
      if ((partial.length - i).isOdd) {
        n *= 2;
        if (n > 9) n -= 9;
      }
      sum += n;
    }
    return ('$partial${(10 - sum % 10) % 10}', d.substring(9, 12));
  }

  @override
  Future<CardList> cards() async {
    final u = _me;
    return CardList(cards: [for (final c in u.cards.values) _withCard(c)], max: maxCards, sandbox: true);
  }

  @override
  Future<VirtualCard> createCard(String name) async {
    final u = _me;
    if (u.cards.length >= maxCards) {
      throw ApiException(
        'too_many_cards',
        'You can have up to $maxCards cards. Close one to make another.',
        status: 409,
      );
    }
    final n = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (n.length > 24) throw ApiException('invalid_request', 'A card name is up to 24 characters.', status: 400);
    final id = randomId();
    final now = _now();
    final c = VirtualCard(
      id: id,
      name: n.isEmpty ? 'Online card' : n,
      brand: 'Verve',
      last4: _cardNumber(id).$1.substring(12),
      expiry: '${now.month.toString().padLeft(2, '0')}/${(now.year + 3) % 100}',
      status: CardStatus.active,
      monthlyLimit: 0,
      spentThisMonth: 0,
    );
    return u.cards[id] = c;
  }

  @override
  Future<VirtualCard> freezeCard(String id, bool frozen) async {
    final u = _me;
    return u.cards[id] = _withCard(_card(u, id), status: frozen ? CardStatus.frozen : CardStatus.active);
  }

  @override
  Future<VirtualCard> setCardLimit(String id, int amount) async {
    final u = _me;
    if (amount < 0) throw ApiException('invalid_request', 'A limit cannot be negative.', status: 400);
    return u.cards[id] = _withCard(_card(u, id), limit: amount);
  }

  @override
  Future<CardDetails> cardDetails(String id, String pin) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final c = _card(u, id);
    final (number, cvv) = _cardNumber(id);
    return CardDetails(
      number: number,
      expiry: c.expiry,
      cvv: cvv,
      nameOnCard: (u.name.isEmpty ? 'Avora customer' : u.name).toUpperCase(),
    );
  }

  @override
  Future<void> closeCard(String id, String pin) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    _card(u, id);
    u.cards.remove(id);
  }

  @override
  Future<List<CardPayment>> cardPayments(String id) async {
    final u = _me;
    _card(u, id);
    return (u.cardPayments[id] ?? const []).reversed.toList();
  }

  @override
  Future<CardPayment> testCardPayment(
    String id, {
    required String merchant,
    required int amount,
    required String key,
  }) async {
    final u = _me;
    final seen = u.cardPaymentKeys['$id $key'];
    if (seen != null) return seen;
    final c = _withCard(_card(u, id));
    final reason = c.frozen
        ? 'card frozen'
        : u.frozen
        ? 'account frozen'
        : c.monthlyLimit > 0 && c.spentThisMonth + amount > c.monthlyLimit
        ? 'over monthly limit'
        : amount > u.balance
        ? 'insufficient funds'
        : '';
    final p = CardPayment(
      id: randomId(),
      merchant: merchant,
      amount: amount,
      approved: reason.isEmpty,
      declineReason: reason,
      createdAt: _now(),
    );
    (u.cardPayments[id] ??= []).add(p);
    u.cardPaymentKeys['$id $key'] = p;
    if (reason.isEmpty) {
      u.balance -= amount;
      u.lines.add(
        StatementLine(
          kind: 'card_payment',
          description: 'Card payment · $merchant',
          ref: p.id,
          amount: -amount,
          at: _now(),
        ),
      );
      _notify(u, 'card', '${formatNaira(amount)} paid with your card', 'At $merchant.', p.id);
      _afterSpend(u, p.id, amount);
    } else {
      _notify(
        u,
        'card',
        'Card payment of ${formatNaira(amount)} declined',
        'At $merchant. ${switch (reason) {
          'card frozen' => 'Your card is frozen. Unfreeze it in Cards if this was you.',
          'over monthly limit' => 'It would take the card over its monthly limit. You can raise the limit in Cards.',
          _ => 'Your balance was too low. Add money and try again.',
        }}',
        p.id,
      );
    }
    return p;
  }

  /// Tells the customer once a month when a budget reaches 80%, then 100%.
  void _budgetAlerts(_DemoUser u) {
    final m = _insights(u, _now());
    final month = '${m.month.year}-${m.month.month}';
    for (final (c, spent, budget) in [
      (allSpending, m.moneyOut, m.budget),
      for (final c in m.categories) (c.category, c.amount, c.budget),
    ]) {
      if (budget == 0 || spent * 100 < budget * 80) continue;
      final full = spent >= budget;
      if (!u.budgetAlerts.add('$month $c ${full ? 100 : 80}')) continue;
      _notify(
        u,
        'budget',
        full ? "You've reached your ${_budgetLabels[c]} budget" : '80% of your ${_budgetLabels[c]} budget used',
        "You've spent ${formatNaira(spent)} of ${formatNaira(budget)} this month.",
      );
    }
  }

  @override
  Future<Insights> insights({DateTime? month}) async => _insights(_me, month ?? _now());

  @override
  Future<Map<String, int>> budgets() async => Map.of(_me.budgets);

  @override
  Future<Map<String, int>> setBudget(String category, int amount) async {
    final u = _me;
    if (category != allSpending && !spendCategories.contains(category)) {
      throw ApiException('invalid_request', 'Unknown category.', status: 400);
    }
    if (amount < 0) throw ApiException('invalid_request', 'A budget cannot be negative.', status: 400);
    if (amount == 0) {
      u.budgets.remove(category);
    } else {
      u.budgets[category] = amount;
    }
    return budgets();
  }

  @override
  Future<P2PTransfer> p2pTransfer(String id) async {
    final t = _me.p2p[id];
    if (t == null) throw ApiException('not_found', 'Not found.', status: 404);
    return t;
  }

  static const referralReward = 50000;

  String _code(_DemoUser u) => 'AVDEMO${u.id.toString().padLeft(2, '0')}';

  // Scheduled payments. In the demo a schedule runs when the list is opened
  // after its date, or at once with "Run now".

  @override
  Future<ScheduleList> schedules() async {
    final u = _me;
    for (final sc in u.schedules.values.toList()) {
      if (sc.active && !sc.nextRun.isAfter(_now())) await _runSchedule(u, sc);
    }
    final list = u.schedules.values.where((s) => s.status != ScheduleStatus.cancelled).toList()
      ..sort((a, b) => a.done != b.done ? (a.done ? 1 : -1) : a.nextRun.compareTo(b.nextRun));
    return ScheduleList(schedules: list, sandbox: true);
  }

  @override
  Future<Schedule> createSchedule({
    required ScheduleKind kind,
    required String name,
    required int amount,
    required Frequency frequency,
    required DateTime startsAt,
    required ScheduleTarget target,
    required String pin,
  }) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final now = _now();
    if (startsAt.isBefore(now.subtract(const Duration(minutes: 5))) ||
        startsAt.isAfter(now.add(const Duration(days: 366)))) {
      throw ApiException('invalid_request', 'Pick a start date from today to a year ahead.', status: 400);
    }
    if (u.schedules.values.where((s) => s.active || s.paused).length >= 20) {
      throw ApiException('invalid_request', 'You can have up to 20 scheduled payments.', status: 400);
    }
    final t = switch (kind) {
      ScheduleKind.transfer => ScheduleTarget(
        bankCode: target.bankCode,
        accountNumber: target.accountNumber,
        accountName: await nameEnquiry(bankCode: target.bankCode, accountNumber: target.accountNumber),
      ),
      ScheduleKind.avora => () {
        final p = _find(target.to);
        return ScheduleTarget(to: p.tag.isNotEmpty ? '@${p.tag}' : target.to, accountName: _person(p).name);
      }(),
      ScheduleKind.bill => ScheduleTarget(
        billerId: target.billerId,
        planCode: target.planCode,
        customer: target.customer,
        accountName: await validateBillCustomer(billerId: target.billerId, customer: target.customer),
      ),
      ScheduleKind.savings => () {
        final p = _ownPot(u, target.potId);
        if (p.kind != PotKind.goal) {
          throw ApiException('invalid_request', 'Scheduled saving goes into an open goal pot.', status: 400);
        }
        return ScheduleTarget(potId: p.id, accountName: p.name);
      }(),
    };
    if (kind == ScheduleKind.bill) {
      final b = _biller(target.billerId);
      if (b.hasPlans) amount = b.plans.firstWhere((p) => p.code == target.planCode).amount;
    }
    name = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (name.isEmpty) name = t.accountName.isEmpty ? kind.label : t.accountName;
    if (name.length > 40) throw ApiException('invalid_request', 'Give it a name of up to 40 characters.', status: 400);
    if (amount <= 0) throw ApiException('invalid_request', 'Amount must be more than zero.', status: 400);
    final sc = Schedule(
      id: randomId(),
      kind: kind,
      name: name,
      amount: amount,
      frequency: frequency,
      startsAt: startsAt,
      nextRun: startsAt,
      runs: 0,
      status: ScheduleStatus.active,
      target: t,
    );
    return u.schedules[sc.id] = sc;
  }

  Schedule _schedule(_DemoUser u, String id) {
    final sc = u.schedules[id];
    if (sc == null || sc.status == ScheduleStatus.cancelled) {
      throw ApiException('schedule_not_found', 'That scheduled payment no longer exists.', status: 404);
    }
    return sc;
  }

  @override
  Future<Schedule> pauseSchedule(String id, bool paused) async {
    final u = _me;
    final sc = _schedule(u, id);
    if (sc.done) throw ApiException('invalid_request', 'This payment has finished.', status: 400);
    if (!paused && sc.paused) {
      // Resuming skips the runs that were missed while paused.
      var n = sc.runs;
      var next = sc.nextRun;
      while (sc.frequency != Frequency.once && next.isBefore(_now())) {
        next = sc.frequency.at(sc.startsAt, ++n);
      }
      return u.schedules[id] = sc.copyWith(status: ScheduleStatus.active, nextRun: next);
    }
    return u.schedules[id] = sc.copyWith(status: paused ? ScheduleStatus.paused : ScheduleStatus.active);
  }

  @override
  Future<void> cancelSchedule(String id) async {
    final u = _me;
    u.schedules[id] = _schedule(u, id).copyWith(status: ScheduleStatus.cancelled);
  }

  @override
  Future<Schedule> runScheduleNow(String id) async {
    final u = _me;
    final sc = _schedule(u, id);
    if (!sc.active) throw ApiException('invalid_request', 'Resume it first.', status: 400);
    return _runSchedule(u, sc);
  }

  Future<Schedule> _runSchedule(_DemoUser u, Schedule sc) async {
    final key = 'schedule:${sc.id}:${sc.runs}';
    final t = sc.target;
    String? failure;
    try {
      switch (sc.kind) {
        case ScheduleKind.transfer:
          await send(
            bankCode: t.bankCode,
            accountNumber: t.accountNumber,
            amount: sc.amount,
            narration: sc.name,
            pin: u.pin,
            idempotencyKey: key,
          );
        case ScheduleKind.avora:
          await sendToAvora(to: t.to, amount: sc.amount, note: sc.name, pin: u.pin, idempotencyKey: key);
        case ScheduleKind.bill:
          final p = await payBill(
            billerId: t.billerId,
            planCode: t.planCode.isEmpty ? null : t.planCode,
            customer: t.customer,
            amount: sc.amount,
            pin: u.pin,
            idempotencyKey: key,
          );
          if (p.status == BillStatus.refunded) failure = 'The biller declined it, so the money came back.';
        case ScheduleKind.savings:
          await depositToPot(t.potId, sc.amount, idempotencyKey: key);
      }
    } on ApiException catch (e) {
      failure = switch (e.code) {
        'insufficient_funds' => 'Your balance was too low.',
        'savings_closed' || 'not_found' => 'That savings pot is closed.',
        'person_not_found' => "That Avora customer can't be found any more.",
        _ => e.message,
      };
    }
    final now = _now();
    var n = sc.runs + 1;
    var next = sc.frequency.at(sc.startsAt, n);
    while (sc.frequency != Frequency.once && !next.isAfter(now)) {
      next = sc.frequency.at(sc.startsAt, ++n);
    }
    final ran = u.schedules[sc.id] = sc.copyWith(
      runs: sc.runs + 1,
      nextRun: next,
      status: sc.frequency == Frequency.once ? ScheduleStatus.done : null,
      lastRunAt: now,
      lastOk: failure == null,
      lastMessage: failure ?? 'Sent',
    );
    if (failure == null) {
      _notify(u, 'schedule', 'Scheduled: ${formatNaira(sc.amount)} for ${sc.name}', 'Paid as planned.', sc.id);
    } else {
      _notify(
        u,
        'schedule',
        "${sc.name} didn't go",
        sc.frequency == Frequency.once
            ? '$failure You can pay it from the app.'
            : "$failure We'll try again at the next date.",
        sc.id,
      );
    }
    return ran;
  }

  // Split bills. Everyone in the demo shares one list; demo people pay
  // what they're asked a few seconds later.

  final _splits = <String, _DemoSplit>{};

  void _askNewcomer(_DemoUser u) {
    final tolu = _users[demoPeople.first.$1]!;
    final id = randomId();
    _splits[id] = _DemoSplit(id, tolu, 'Suya night', 750000, [_DemoShare(u, 250000)], _now());
    _notify(
      u,
      'split',
      '${_who(tolu)} asked you for ${formatNaira(250000)}',
      'For Suya night. Open it to pay or decline.',
      id,
    );
  }

  bool _isDemoPerson(_DemoUser u) => demoPeople.any((p) => p.$1 == u.phone);

  /// Demo people pay their share once it has waited [pendingFor].
  void _settleDemoShares(_DemoSplit sp) {
    for (final x in sp.shares) {
      if (x.status != ShareStatus.pending || !_isDemoPerson(x.user)) continue;
      if (_now().difference(sp.createdAt) < pendingFor) continue;
      _payShare(sp, x);
    }
  }

  void _payShare(_DemoSplit sp, _DemoShare x) {
    final id = randomId();
    final at = _now();
    final from = x.user;
    final to = sp.creator;
    from.balance -= x.amount;
    to.balance += x.amount;
    from.lines.add(StatementLine(kind: 'p2p_out', description: 'To ${_who(to)}', ref: id, amount: -x.amount, at: at));
    to.lines.add(StatementLine(kind: 'p2p_in', description: 'From ${_who(from)}', ref: id, amount: x.amount, at: at));
    from.p2p[id] = P2PTransfer(
      id: id,
      outgoing: true,
      amount: x.amount,
      note: sp.title,
      other: _person(to),
      createdAt: at,
    );
    to.p2p[id] = P2PTransfer(
      id: id,
      outgoing: false,
      amount: x.amount,
      note: sp.title,
      other: _person(from),
      createdAt: at,
    );
    x.status = ShareStatus.paid;
    _notify(to, 'split', '${_who(from)} paid ${formatNaira(x.amount)}', 'For ${sp.title}.', sp.id);
  }

  SplitBill _splitFor(_DemoUser viewer, _DemoSplit sp) => SplitBill(
    id: sp.id,
    title: sp.title,
    total: sp.total,
    creator: _who(sp.creator),
    mine: sp.creator == viewer,
    shares: [
      for (final x in [...sp.shares]..sort((a, b) => b.amount.compareTo(a.amount)))
        SplitShare(name: x.user.name, tag: x.user.tag, amount: x.amount, status: x.status, you: x.user == viewer),
    ],
    collected: sp.shares.where((x) => x.status == ShareStatus.paid).fold(0, (a, x) => a + x.amount),
    createdAt: sp.createdAt,
  );

  _DemoSplit _visibleSplit(_DemoUser u, String id) {
    final sp = _splits[id];
    if (sp == null || (sp.creator != u && !sp.shares.any((x) => x.user == u))) {
      throw ApiException('split_not_found', 'That split no longer exists.', status: 404);
    }
    _settleDemoShares(sp);
    return sp;
  }

  @override
  Future<List<SplitBill>> splits() async {
    final u = _me;
    final mine = _splits.values.where((sp) => sp.creator == u || sp.shares.any((x) => x.user == u)).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return [for (final sp in mine) _splitFor(u, _visibleSplit(u, sp.id))];
  }

  @override
  Future<SplitBill> split(String id) async {
    final u = _me;
    return _splitFor(u, _visibleSplit(u, id));
  }

  @override
  Future<SplitBill> createSplit({
    required String title,
    required int total,
    required List<(String, int)> people,
  }) async {
    final u = _me;
    title = title.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (title.isEmpty || title.length > 40) {
      throw ApiException('invalid_request', "What's it for? (up to 40 characters)", status: 400);
    }
    if (people.isEmpty || people.length > 10) {
      throw ApiException('invalid_request', 'Ask 1 to 10 people.', status: 400);
    }
    final shares = <_DemoShare>[];
    for (final (to, amount) in people) {
      final other = _find(to);
      if (amount <= 0) throw ApiException('invalid_request', 'Every share must be more than ₦0.', status: 400);
      if (shares.any((x) => x.user == other)) {
        throw ApiException('invalid_request', 'Each person can be asked once.', status: 400);
      }
      shares.add(_DemoShare(other, amount));
    }
    if (total <= 0 || shares.fold(0, (a, x) => a + x.amount) > total) {
      throw ApiException('invalid_request', 'The shares add up to more than the bill.', status: 400);
    }
    final id = randomId();
    final sp = _splits[id] = _DemoSplit(id, u, title, total, shares, _now());
    for (final x in shares) {
      _notify(
        x.user,
        'split',
        '${_who(u)} asked you for ${formatNaira(x.amount)}',
        'For $title. Open it to pay or decline.',
        id,
      );
    }
    return _splitFor(u, sp);
  }

  _DemoShare _myShare(_DemoUser u, String id) {
    final sp = _visibleSplit(u, id);
    final x = sp.shares.where((x) => x.user == u).firstOrNull;
    if (x == null) throw ApiException('split_not_found', 'That split no longer exists.', status: 404);
    if (x.status != ShareStatus.pending) {
      throw ApiException('split_settled', "You've already answered this one.", status: 409);
    }
    return x;
  }

  @override
  Future<SplitBill> paySplit(String id, String pin) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final x = _myShare(u, id);
    final sp = _splits[id]!;
    final to = sp.creator.tag.isNotEmpty ? '@${sp.creator.tag}' : sp.creator.phone;
    final t = await sendToAvora(to: to, amount: x.amount, note: sp.title, pin: pin, idempotencyKey: 'split:$id');
    x.status = ShareStatus.paid;
    // sendToAvora told the creator about the money; say what it was for.
    sp.creator.notifications.removeLast();
    _notify(sp.creator, 'split', '${_who(u)} paid ${formatNaira(t.amount)}', 'For ${sp.title}.', id);
    return _splitFor(u, sp);
  }

  @override
  Future<SplitBill> declineSplit(String id) async {
    final u = _me;
    final x = _myShare(u, id);
    final sp = _splits[id]!;
    x.status = ShareStatus.declined;
    _notify(sp.creator, 'split', '${_who(u)} declined ${formatNaira(x.amount)}', 'For ${sp.title}.', id);
    return _splitFor(u, sp);
  }

  // Savings circles. Demo people join a few seconds after they're invited,
  // and pay each round a few seconds after it opens, with their own demo
  // money.

  final _circles = <String, _DemoCircle>{};

  static const circleMin = 50000;
  static const circleMax = 100000000;

  DateTime _dueAt(_DemoCircle c, int round) => c.frequency == CircleFrequency.weekly
      ? c.startedAt!.add(Duration(days: 7 * (round - 1)))
      : DateTime(c.startedAt!.year, c.startedAt!.month + round - 1, c.startedAt!.day, c.startedAt!.hour);

  List<_DemoMember> _joined(_DemoCircle c) =>
      c.members.where((m) => m.status == CircleMemberStatus.joined).toList()
        ..sort((a, b) => a.position.compareTo(b.position));

  bool _paid(_DemoCircle c, _DemoUser u) => c.paid.contains('${c.round}:${u.id}');

  SavingsCircle _circleFor(_DemoUser viewer, _DemoCircle c) {
    final joined = _joined(c);
    final me = c.members.where((m) => m.user == viewer).firstOrNull;
    final active = c.status == CircleStatus.active;
    final to = active && c.round <= joined.length ? joined[c.round - 1].user : null;
    return SavingsCircle(
      id: c.id,
      name: c.name,
      amount: c.amount,
      frequency: c.frequency,
      status: c.status,
      round: c.round,
      rounds: joined.length,
      pot: c.amount * joined.length,
      collected: active ? joined.where((m) => _paid(c, m.user)).length * c.amount : 0,
      paidOut: c.payouts.length * c.amount * joined.length,
      payoutTo: to == null ? '' : _who(to),
      creator: _who(c.creator),
      mine: c.creator == viewer,
      myTurn: me != null && me.status == CircleMemberStatus.joined ? me.position : 0,
      members: [
        for (final m in [...c.members]..sort((a, b) => a.position.compareTo(b.position)))
          CircleMember(
            name: m.user.name,
            tag: m.user.tag,
            position: m.position,
            status: m.status,
            paid: active && _paid(c, m.user),
            received: c.payouts.values.contains(m.user),
            autopay: m.autopay,
            you: m.user == viewer,
          ),
      ],
      createdAt: c.createdAt,
      dueAt: active ? _dueAt(c, c.round) : null,
      startedAt: c.startedAt,
    );
  }

  _DemoCircle _visibleCircle(_DemoUser u, String id) {
    final c = _circles[id];
    if (c == null || !c.members.any((m) => m.user == u)) {
      throw ApiException('circle_not_found', "We couldn't find that circle.", status: 404);
    }
    _settleCircle(c);
    return c;
  }

  /// Lets demo people answer and pay once they've waited [pendingFor], and
  /// runs autopay for anyone whose round is due.
  void _settleCircle(_DemoCircle c) {
    final now = _now();
    if (c.status == CircleStatus.forming && now.difference(c.createdAt) >= pendingFor) {
      for (final m in c.members) {
        if (m.status == CircleMemberStatus.invited && _isDemoPerson(m.user)) {
          m.status = CircleMemberStatus.joined;
          _notify(
            c.creator,
            'circle',
            '${_who(m.user)} joined ${c.name}',
            'Start the circle once everyone is in.',
            c.id,
          );
        }
      }
    }
    while (c.status == CircleStatus.active) {
      final round = c.round;
      for (final m in _joined(c)) {
        if (_paid(c, m.user)) continue;
        if (_isDemoPerson(m.user) && now.difference(c.roundOpenedAt!) >= pendingFor) {
          m.user.balance += c.amount; // demo money
          _contribute(c, m.user);
        } else if (m.autopay && m.tried < round && !now.isBefore(_dueAt(c, round))) {
          m.tried = round;
          if (m.user.frozen || m.user.balance < c.amount) {
            _notify(
              m.user,
              'circle',
              "${c.name}: contribution didn't go",
              '${m.user.frozen ? 'Your account is frozen.' : 'Your balance was too low.'} '
                  'Add money and pay your share from the circle so the round can pay out.',
              c.id,
            );
          } else {
            _contribute(c, m.user);
            _notify(
              m.user,
              'circle',
              '${formatNaira(c.amount)} paid into ${c.name}',
              'Your round $round contribution went in automatically.',
              c.id,
            );
          }
        }
        if (c.round != round || c.status != CircleStatus.active) break;
      }
      if (c.round == round) break; // nothing more to do this round
    }
  }

  void _contribute(_DemoCircle c, _DemoUser u) {
    if (u.balance < c.amount) {
      throw ApiException(
        'insufficient_funds',
        'Your balance is too low for this payment, including any fee.',
        status: 422,
      );
    }
    u.balance -= c.amount;
    u.lines.add(
      StatementLine(
        kind: 'circle_contribution',
        description: '${c.name} circle, round ${c.round}',
        ref: c.id,
        amount: -c.amount,
        at: _now(),
      ),
    );
    c.paid.add('${c.round}:${u.id}');
    final joined = _joined(c);
    if (joined.any((m) => !_paid(c, m.user))) return;

    final to = joined[c.round - 1].user;
    final pot = c.amount * joined.length;
    to.balance += pot;
    to.lines.add(
      StatementLine(
        kind: 'circle_payout',
        description: 'Payout from ${c.name} circle',
        ref: c.id,
        amount: pot,
        at: _now(),
      ),
    );
    c.payouts[c.round] = to;
    _notify(
      to,
      'money_in',
      '${formatNaira(pot)} received from ${c.name}',
      'Everyone paid for round ${c.round}, so the pot is in your wallet.',
      c.id,
    );
    final done = c.round >= joined.length;
    for (final m in joined) {
      if (m.user == to) continue;
      _notify(
        m.user,
        'circle',
        '${c.name}: round ${c.round} paid out',
        '${_who(to)} took the ${formatNaira(pot)} pot. '
            '${done ? 'That was the last round, so the circle is complete.' : 'Round ${c.round + 1} is next.'}',
        c.id,
      );
    }
    if (done) {
      c.status = CircleStatus.done;
    } else {
      c.round++;
      c.roundOpenedAt = _now();
    }
  }

  @override
  Future<List<SavingsCircle>> circles() async {
    final u = _me;
    final mine =
        _circles.values
            .where(
              (c) =>
                  c.status != CircleStatus.cancelled &&
                  c.members.any((m) => m.user == u && m.status != CircleMemberStatus.declined),
            )
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return [for (final c in mine) _circleFor(u, _visibleCircle(u, c.id))];
  }

  @override
  Future<SavingsCircle> circle(String id) async {
    final u = _me;
    return _circleFor(u, _visibleCircle(u, id));
  }

  @override
  Future<SavingsCircle> createCircle({
    required String name,
    required int amount,
    required CircleFrequency frequency,
    required List<String> people,
  }) async {
    final u = _me;
    name = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    if (name.isEmpty || name.length > 40) {
      throw ApiException('invalid_request', 'Give the circle a name of up to 40 characters.', status: 400);
    }
    if (amount < circleMin || amount > circleMax) {
      throw ApiException(
        'invalid_request',
        'Each contribution must be between ${formatNaira(circleMin)} and ${formatNaira(circleMax)}.',
        status: 400,
      );
    }
    if (people.isEmpty || people.length > 11) {
      throw ApiException('invalid_request', 'Invite 1 to 11 people.', status: 400);
    }
    final id = randomId();
    final c = _DemoCircle(id, u, name, amount, frequency, _now())
      ..members.add(_DemoMember(u, 1, CircleMemberStatus.joined));
    for (final to in people) {
      final other = _find(to);
      if (c.members.any((m) => m.user == other)) {
        throw ApiException('invalid_request', 'Each person can be invited once.', status: 400);
      }
      c.members.add(_DemoMember(other, c.members.length + 1, CircleMemberStatus.invited));
    }
    _circles[id] = c;
    for (final m in c.members.skip(1)) {
      _notify(
        m.user,
        'circle',
        '${_who(u)} invited you to a savings circle',
        '$name: ${formatNaira(amount)} ${frequency.name} each, and you\'d take the pot in round ${m.position}. '
            'Open it to join or decline.',
        id,
      );
    }
    return _circleFor(u, c);
  }

  _DemoMember _invitation(_DemoUser u, _DemoCircle c) {
    if (c.status != CircleStatus.forming) {
      throw ApiException('circle_state', 'This circle has already started.', status: 409);
    }
    final m = c.members.firstWhere((m) => m.user == u);
    if (m.status != CircleMemberStatus.invited) {
      throw ApiException('circle_state', "You've already answered.", status: 409);
    }
    return m;
  }

  @override
  Future<SavingsCircle> joinCircle(String id, {required String pin, bool autopay = false}) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final c = _visibleCircle(u, id);
    final m = _invitation(u, c)
      ..status = CircleMemberStatus.joined
      ..autopay = autopay;
    _notify(c.creator, 'circle', '${_who(m.user)} joined ${c.name}', 'Start the circle once everyone is in.', id);
    return _circleFor(u, c);
  }

  @override
  Future<SavingsCircle> declineCircle(String id) async {
    final u = _me;
    final c = _visibleCircle(u, id);
    _invitation(u, c).status = CircleMemberStatus.declined;
    _notify(c.creator, 'circle', '${_who(u)} declined ${c.name}', 'Start the circle once everyone is in.', id);
    return _circleFor(u, c);
  }

  @override
  Future<SavingsCircle> startCircle(String id) async {
    final u = _me;
    final c = _visibleCircle(u, id);
    if (c.creator != u) throw ApiException('circle_state', 'Only ${_who(c.creator)} can start it.', status: 409);
    if (c.status != CircleStatus.forming) {
      throw ApiException('circle_state', 'This circle has already started.', status: 409);
    }
    final joined = _joined(c);
    if (joined.length < 2) {
      throw ApiException('circle_state', 'At least one other person needs to join first.', status: 409);
    }
    for (final m in c.members) {
      if (m.status == CircleMemberStatus.invited) {
        m.status = CircleMemberStatus.declined;
        m.position = 0;
      }
    }
    for (var i = 0; i < joined.length; i++) {
      joined[i].position = i + 1;
    }
    c
      ..status = CircleStatus.active
      ..round = 1
      ..startedAt = _now()
      ..roundOpenedAt = _now();
    for (final m in joined) {
      _notify(
        m.user,
        'circle',
        '${c.name} has started',
        'Put in ${formatNaira(c.amount)} ${c.frequency.name}. Your turn to take the '
            '${formatNaira(c.amount * joined.length)} pot is round ${m.position}.',
        id,
      );
    }
    _settleCircle(c);
    return _circleFor(u, c);
  }

  @override
  Future<void> cancelCircle(String id) async {
    final u = _me;
    final c = _visibleCircle(u, id);
    if (c.creator != u || c.status != CircleStatus.forming) {
      throw ApiException(
        'circle_state',
        "Only a circle that hasn't started can be cancelled, by whoever started it.",
        status: 409,
      );
    }
    c.status = CircleStatus.cancelled;
  }

  @override
  Future<SavingsCircle> setCircleAutopay(String id, {required bool on, String pin = ''}) async {
    final u = _me;
    if (on && u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final c = _visibleCircle(u, id);
    final m = c.members.firstWhere((m) => m.user == u);
    if (m.status != CircleMemberStatus.joined) {
      throw ApiException('not_member', "You haven't joined this circle.", status: 403);
    }
    m.autopay = on;
    _settleCircle(c);
    return _circleFor(u, c);
  }

  @override
  Future<SavingsCircle> payCircle(String id, String pin) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    final c = _visibleCircle(u, id);
    final m = c.members.firstWhere((m) => m.user == u);
    if (m.status != CircleMemberStatus.joined) {
      throw ApiException('not_member', "You haven't joined this circle.", status: 403);
    }
    if (c.status != CircleStatus.active) {
      throw ApiException('circle_state', "This circle isn't collecting right now.", status: 409);
    }
    if (_paid(c, u)) throw ApiException('circle_paid', "You've already paid for this round.", status: 409);
    if (u.frozen) {
      throw ApiException(
        'account_frozen',
        'Your account is frozen, so no money can leave it. Unfreeze it with your PIN under Me → Security.',
        status: 403,
      );
    }
    _contribute(c, u);
    return _circleFor(u, c);
  }

  // Rewards. The same prizes and tasks as the backend's placeholders.
  static const _checkinPrizes = [
    RewardPrize(cash: 1000),
    RewardPrize(cash: 1000),
    RewardPrize(cash: 2000),
    RewardPrize(cash: 1000),
    RewardPrize(cash: 2000),
    RewardPrize(cash: 3000),
    RewardPrize(voucher: 20000, category: BillCategory.data, minSpend: 100000),
  ];

  static const _tasks = [
    ('welcome', 'Welcome to Avora', RewardPrize(voucher: 10000, category: BillCategory.data, minSpend: 50000)),
    ('tag', 'Claim your @tag', RewardPrize(cash: 5000)),
    ('first_bill', 'Pay your first bill', RewardPrize(voucher: 10000, minSpend: 100000)),
    ('spend_save', 'Turn on save as you spend', RewardPrize(cash: 5000)),
    ('verify', 'Verify your BVN or NIN', RewardPrize(voucher: 10000, category: BillCategory.airtime, minSpend: 50000)),
    ('circle', 'Pay into a savings circle', RewardPrize(cash: 20000)),
  ];

  bool _taskDone(_DemoUser u, String id) => switch (id) {
    'welcome' => true,
    'tag' => u.tag.isNotEmpty,
    'first_bill' => u.bills.values.any((b) => b.status == BillStatus.success),
    'spend_save' => u.roundUp.potId.isNotEmpty,
    'verify' => _tier(u) >= 2,
    'circle' => u.lines.any((l) => l.kind == 'circle_contribution'),
    _ => false,
  };

  DateTime _day(DateTime t) => DateTime(t.year, t.month, t.day);

  /// The streak as of today, and whether today's check-in is done.
  (int, bool) _streak(_DemoUser u) {
    final last = u.lastCheckin;
    if (last == null) return (0, false);
    final today = _day(_now());
    if (last == today) return (u.streak, true);
    if (last == today.subtract(const Duration(days: 1)) && u.streak < 7) return (u.streak, false);
    return (0, false);
  }

  Voucher _voucher(_DemoUser u, String id, BillCategory c, int amount) {
    final v = u.vouchers.where((v) => v.id == id).firstOrNull;
    ApiException no(String why) => ApiException('voucher', why, status: 422);
    if (v == null) throw no("We couldn't find that voucher.");
    if (!v.expiresAt.isAfter(_now())) throw no('That voucher has expired.');
    if (c == BillCategory.betting) throw no("Vouchers can't be used for betting.");
    if (v.category != null && v.category != c) throw no('That voucher is for ${v.category!.name}.');
    if (amount < v.minSpend) throw no('That voucher is for ${formatNaira(v.minSpend)} or more.');
    return v;
  }

  void _pay(_DemoUser u, String source, String what, RewardPrize p) {
    if (p.cash > 0) {
      u.balance += p.cash;
      u.lines.add(StatementLine(kind: 'reward', description: 'Reward: $what', ref: source, amount: p.cash, at: _now()));
    }
    if (p.voucher > 0) {
      u.vouchers.add(
        Voucher(
          id: randomId(),
          category: p.category,
          amount: p.voucher,
          minSpend: p.minSpend,
          source: source,
          expiresAt: _now().add(const Duration(days: 14)),
        ),
      );
      _notify(u, 'reward', 'You got a ${formatNaira(p.voucher)} voucher', '$what. Use it within 14 days.');
    }
  }

  @override
  Future<RewardsSummary> rewards() async {
    final u = _me;
    final (streak, today) = _streak(u);
    final month = DateTime(_now().year, _now().month);
    final vouchers = u.vouchers.where((v) => v.expiresAt.isAfter(_now())).toList()
      ..sort((a, b) => a.expiresAt.compareTo(b.expiresAt));
    return RewardsSummary(
      streak: streak,
      checkedInToday: today,
      checkinPrizes: _checkinPrizes,
      vouchers: vouchers,
      tasks: [
        for (final (id, title, prize) in _tasks)
          RewardTask(id: id, title: title, prize: prize, done: _taskDone(u, id), claimed: u.claimed.contains(id)),
      ],
      cashbackMonth: u.lines
          .where((l) => l.kind == 'cashback' && !l.at.isBefore(month))
          .fold(0, (a, l) => a + l.amount),
      rewardsMonth:
          u.lines.where((l) => l.kind == 'reward' && !l.at.isBefore(month)).fold(0, (a, l) => a + l.amount) +
          u.bills.values
              .where((b) => b.status == BillStatus.success && !b.createdAt.isBefore(month))
              .fold(0, (a, b) => a + b.voucherAmount),
    );
  }

  @override
  Future<(RewardsSummary, RewardPrize)> checkIn() async {
    final u = _me;
    var (streak, today) = _streak(u);
    if (today) throw ApiException('checked_in', "You've already checked in today. Come back tomorrow.", status: 409);
    streak++;
    u.streak = streak;
    u.lastCheckin = _day(_now());
    final prize = _checkinPrizes[streak - 1];
    _pay(u, 'checkin', 'Daily check-in, day $streak', prize);
    return (await rewards(), prize);
  }

  @override
  Future<(RewardsSummary, RewardPrize)> claimRewardTask(String id) async {
    final u = _me;
    final task = _tasks.where((t) => t.$1 == id).firstOrNull;
    if (task == null) throw ApiException('not_found', "We couldn't find that task.", status: 404);
    if (!_taskDone(u, id)) {
      throw ApiException('task_not_done', 'Finish this task first, then claim your reward.', status: 409);
    }
    if (!u.claimed.add(id)) throw ApiException('task_claimed', "You've already claimed this reward.", status: 409);
    _pay(u, 'task:$id', task.$2, task.$3);
    return (await rewards(), task.$3);
  }

  @override
  Future<Earnings> earnings() async {
    final u = _me;
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final month = DateTime(now.year, now.month);
    const sources = {'cashback': 'cashback', 'referral_reward': 'referrals', 'reward': 'rewards'};
    final all = {'cashback': 0, 'profit': 0, 'referrals': 0, 'rewards': 0};
    final thisMonth = {'cashback': 0, 'profit': 0, 'referrals': 0, 'rewards': 0};
    var day = 0;
    void add(String k, int amount, DateTime at) {
      all[k] = all[k]! + amount;
      if (!at.isBefore(month)) thisMonth[k] = thisMonth[k]! + amount;
      if (!at.isBefore(today)) day += amount;
    }

    for (final l in u.lines) {
      final k = sources[l.kind];
      if (k != null) add(k, l.amount, l.at);
    }
    for (final b in u.bills.values) {
      if (b.status == BillStatus.success && b.voucherAmount > 0) add('rewards', b.voucherAmount, b.createdAt);
    }
    all['profit'] = u.pots.values.fold(0, (a, p) => a + p.profitEarned);
    return Earnings(
      today: day,
      month: thisMonth.values.fold(0, (a, b) => a + b),
      allTime: all.values.fold(0, (a, b) => a + b),
      bySource: all,
      monthBy: thisMonth,
    );
  }

  @override
  Future<ReferralSummary> referrals() async {
    final u = _me;
    final invited = _users.values.where((x) => x.referrer == u).toList();
    final rewarded = invited.where((x) => x.referralPaid).length;
    return ReferralSummary(
      code: _code(u),
      reward: referralReward,
      invited: invited.length,
      rewarded: rewarded,
      earned: rewarded * referralReward,
      joinedWith: u.referrer == null ? '' : _code(u.referrer!),
      canAddCode: u.referrer == null,
    );
  }

  @override
  Future<ReferralSummary> joinReferral(String code) async {
    final u = _me;
    final c = code.trim().toUpperCase();
    if (c.isEmpty) throw ApiException('invalid_request', 'Enter a code.', status: 400);
    final referrer = _users.values.where((x) => _code(x) == c).firstOrNull;
    if (referrer == null) {
      throw ApiException('unknown_code', "We don't recognise that invite code. Check it and try again.", status: 404);
    }
    if (referrer == u) {
      throw ApiException('own_code', "That's your own invite code. Share it with friends instead.", status: 400);
    }
    if (u.referrer != null) {
      throw ApiException('code_used', "You've already joined with an invite code.", status: 409);
    }
    u.referrer = referrer;
    if (_tier(u) >= 2) _rewardReferrer(u);
    return referrals();
  }

  void _rewardReferrer(_DemoUser u) {
    final r = u.referrer;
    if (r == null || u.referralPaid) return;
    u.referralPaid = true;
    r.balance += referralReward;
    r.lines.add(
      StatementLine(
        kind: 'referral_reward',
        description: 'Referral reward',
        ref: '',
        amount: referralReward,
        at: _now(),
      ),
    );
    _notify(
      r,
      'money_in',
      '${formatNaira(referralReward)} referral reward',
      'A friend you invited just verified their account. Thanks for spreading the word!',
    );
  }

  @override
  Future<List<HelpArticle>> helpArticles() async => demoHelpArticles();

  @override
  Future<List<SupportMessage>> supportMessages() async => List.of(_me.support);

  @override
  Future<List<SupportMessage>> sendSupportMessage(String body) async {
    final u = _me;
    final text = body.trim();
    if (text.isEmpty) throw ApiException('invalid_request', 'Write a message.', status: 400);
    u.support.add(SupportMessage(id: u.support.length + 1, sender: 'customer', body: text, createdAt: _now()));
    u.support.add(
      SupportMessage(id: u.support.length + 1, sender: 'bot', body: supportAnswer(text), createdAt: _now()),
    );
    return List.of(u.support);
  }

  @override
  Future<bool> frozen() async => _me.frozen;

  @override
  Future<void> freeze() async {
    final u = _me;
    if (u.frozen) return;
    u.frozen = true;
    u.devices.removeWhere((d) => !d.thisPhone);
    _notify(
      u,
      'security',
      'Account frozen',
      'No money can leave your account, and your other phones were signed out. Money can still come in. '
          "Unfreeze it with your PIN under Me → Security when you're ready.",
    );
  }

  @override
  Future<void> unfreeze(String pin) async {
    final u = _me;
    if (u.pin != pin) throw ApiException('wrong_pin', 'That PIN is wrong.', status: 401);
    if (!u.frozen) return;
    u.frozen = false;
    _notify(
      u,
      'security',
      'Account unfrozen',
      "Money can leave your account again. If you didn't do this, freeze it now and chat with us.",
    );
  }

  @override
  Future<PeriodStatement> periodStatement({required DateTime from, required DateTime to}) async {
    final u = _me;
    for (final t in u.transfers.values) {
      _settle(u, t);
    }
    final start = DateTime(from.year, from.month, from.day);
    final end = DateTime(to.year, to.month, to.day + 1);
    if (end.isBefore(start.add(const Duration(days: 1)))) {
      throw ApiException('invalid_request', 'The end date must be on or after the start date.', status: 400);
    }
    final opening = u.lines.where((l) => l.at.isBefore(start)).fold<int>(0, (a, l) => a + l.amount);
    final lines = u.lines.where((l) => !l.at.isBefore(start) && l.at.isBefore(end)).toList();
    final moneyIn = lines.where((l) => l.amount > 0).fold<int>(0, (a, l) => a + l.amount);
    final moneyOut = lines.where((l) => l.amount < 0).fold<int>(0, (a, l) => a - l.amount);
    return PeriodStatement(
      accountName: u.name,
      accountNumber: u.accountNumber,
      from: start,
      to: DateTime(to.year, to.month, to.day),
      openingBalance: opening,
      moneyIn: moneyIn,
      moneyOut: moneyOut,
      closingBalance: opening + moneyIn - moneyOut,
      lines: lines,
    );
  }

  @override
  Future<ProblemReport> reportProblem({required String ref, required ProblemReason reason, String details = ''}) async {
    final u = _me;
    details = details.trim();
    if (reason == ProblemReason.other && details.isEmpty) {
      throw ApiException('invalid_request', 'Tell us what went wrong.', status: 400);
    }
    final line = u.lines.where((l) => ref.isNotEmpty && l.ref == ref).firstOrNull;
    if (line == null) throw ApiException('not_found', "We couldn't find that payment or report.", status: 404);
    if (u.reports.any((r) => r.ref == ref && r.status == ProblemStatus.open)) {
      throw ApiException(
        'dispute_open',
        "You've already reported this payment. We'll reply in your notifications.",
        status: 409,
      );
    }
    final r = ProblemReport(
      id: randomId(),
      ref: ref,
      description: line.description,
      amount: line.amount,
      reason: reason,
      details: details,
      status: ProblemStatus.open,
      answer: '',
      createdAt: _now(),
    );
    u.reports.add(r);
    _notify(
      u,
      'dispute',
      "We're looking into it",
      "We got your report about ${line.description} (${formatNaira(line.amount.abs())}). ${switch (reason) {
        ProblemReason.wrongAccount => "We'll ask the receiving bank to contact the account holder and return it. "
            "Banks can only send it back with the holder's agreement, and it goes best when reported quickly. "
            "We'll reply here.",
        ProblemReason.scam => "We'll ask the receiving bank to hold whatever is left in that account. "
            'If anyone else has your PIN or phone, freeze your account now under Me → Security. '
            "We'll reply here.",
        _ => "We'll reply here, usually within 24 hours.",
      }}",
      r.id,
    );
    return r;
  }

  @override
  Future<List<ProblemReport>> problemReports() async => _me.reports.reversed.toList();

  @override
  Future<void> logout() async {
    _tokens.remove(credentials.token);
    await credentials.setToken(null);
  }
}

class _DemoUser {
  _DemoUser(this.id, this.accountNumber, this.pin);

  final int id;
  final String accountNumber;
  String pin;
  int balance = 0;
  bool bvn = false;
  bool nin = false;
  String legalName = '';
  String dob = '';
  String address = '';
  String addressStatus = 'none';
  String review = 'clear';
  final devices = <Device>[];
  String phone = '';
  String name = '';
  String tag = '';
  final p2p = <String, P2PTransfer>{};
  final p2pByKey = <String, String>{};
  final support = <SupportMessage>[];
  _DemoUser? referrer;
  bool referralPaid = false;
  final notifications = <AppNotification>[];
  final lines = <StatementLine>[];
  final transfers = <String, Transfer>{};
  final byKey = <String, String>{};
  final bills = <String, BillPayment>{};
  final billsByKey = <String, String>{};
  final pots = <String, SavingsPot>{};
  final potsByKey = <String, String>{};
  final potMoves = <String>{};
  final budgets = <String, int>{};
  final cards = <String, VirtualCard>{};
  final cardPayments = <String, List<CardPayment>>{};
  final cardPaymentKeys = <String, CardPayment>{};
  var roundUp = const RoundUp(potId: '', step: 10000);
  final budgetAlerts = <String>{}; // "2026-10 data 80"
  final schedules = <String, Schedule>{};
  bool frozen = false;
  final reports = <ProblemReport>[];
  final vouchers = <Voucher>[];
  DateTime? lastCheckin; // the day
  int streak = 0;
  final claimed = <String>{};
  var autoSave = const AutoSave();
  DateTime? sweptOn; // the day auto-save last ran
  DateTime? profitDay; // daily profit is shared up to (not including) this day
}

class _DemoMember {
  _DemoMember(this.user, this.position, this.status);

  final _DemoUser user;
  int position;
  CircleMemberStatus status;
  bool autopay = false;
  int tried = 0; // the last round autopay was tried for
}

class _DemoCircle {
  _DemoCircle(this.id, this.creator, this.name, this.amount, this.frequency, this.createdAt);

  final String id;
  final _DemoUser creator;
  final String name;
  final int amount;
  final CircleFrequency frequency;
  final DateTime createdAt;
  final members = <_DemoMember>[];
  CircleStatus status = CircleStatus.forming;
  int round = 0;
  DateTime? startedAt;
  DateTime? roundOpenedAt;
  final paid = <String>{}; // "round:userId"
  final payouts = <int, _DemoUser>{};
}

class _DemoShare {
  _DemoShare(this.user, this.amount);

  final _DemoUser user;
  final int amount;
  ShareStatus status = ShareStatus.pending;
}

class _DemoSplit {
  _DemoSplit(this.id, this.creator, this.title, this.total, this.shares, this.createdAt);

  final String id;
  final _DemoUser creator;
  final String title;
  final int total;
  final List<_DemoShare> shares;
  final DateTime createdAt;
}

/// How a bill payment reads on the statement; the backend uses the same words.
String billDescription(Biller b, String plan, String customer) => switch (b.category) {
  BillCategory.airtime => '${b.name} airtime · $customer',
  BillCategory.data => '${b.name} data $plan · $customer',
  BillCategory.electricity => '${b.name} · meter $customer',
  BillCategory.tv || BillCategory.internet => '${b.name} $plan · $customer',
  BillCategory.education => '${b.name} $plan',
  BillCategory.betting || BillCategory.transport => '${b.name} top-up · $customer',
  BillCategory.water || BillCategory.government => '${b.name} · $customer',
  BillCategory.insurance => '${b.name} $plan · $customer',
};

class _DemoBvnConsent {
  _DemoBvnConsent(this.user, this.number, this.expires);

  final _DemoUser user;
  final String number;
  final DateTime expires;
  String mode = '';
  bool used = false;
}
