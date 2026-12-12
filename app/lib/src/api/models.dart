class Session {
  Session({required this.token, required this.walletId, required this.newUser, required this.newDevice});

  factory Session.fromJson(Map<String, dynamic> j) => Session(
    token: j['token'] as String,
    walletId: j['wallet_id'] as int,
    newUser: j['new_user'] as bool? ?? false,
    newDevice: j['new_device'] as bool? ?? false,
  );

  final String token;
  final int walletId;
  final bool newUser;
  final bool newDevice;
}

class Wallet {
  Wallet({required this.id, required this.accountNumber, required this.balance});

  factory Wallet.fromJson(Map<String, dynamic> j) =>
      Wallet(id: j['id'] as int, accountNumber: j['account_number'] as String, balance: j['balance'] as int);

  final int id;
  final String accountNumber;
  final int balance; // kobo

  Map<String, dynamic> toJson() => {'id': id, 'account_number': accountNumber, 'balance': balance};
}

class StatementLine {
  StatementLine({
    required this.kind,
    required this.description,
    required this.ref,
    required this.amount,
    required this.at,
  });

  factory StatementLine.fromJson(Map<String, dynamic> j) => StatementLine(
    kind: j['kind'] as String,
    description: j['description'] as String,
    ref: j['ref'] as String? ?? '',
    amount: j['amount'] as int,
    at: DateTime.parse(j['at'] as String),
  );

  final String kind;
  final String description;
  final String ref; // transfer id for transfer lines
  final int amount; // kobo; positive means money in
  final DateTime at;

  bool get isTransfer => kind.startsWith('transfer_');

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'description': description,
    'ref': ref,
    'amount': amount,
    'at': at.toUtc().toIso8601String(),
  };
}

class Quote {
  Quote({required this.amount, required this.fee, required this.total, required this.freeTransfersLeft});

  factory Quote.fromJson(Map<String, dynamic> j) => Quote(
    amount: j['amount'] as int,
    fee: j['fee'] as int,
    total: j['total'] as int,
    freeTransfersLeft: j['free_transfers_left'] as int,
  );

  final int amount;
  final int fee;
  final int total;
  final int freeTransfersLeft;
}

enum TransferStatus { held, sent, delivered, refunded, needsReview }

TransferStatus _status(String s) => switch (s) {
  'held' => TransferStatus.held,
  'sent' => TransferStatus.sent,
  'delivered' => TransferStatus.delivered,
  'refunded' => TransferStatus.refunded,
  _ => TransferStatus.needsReview,
};

class Transfer {
  Transfer({
    required this.id,
    required this.bankCode,
    required this.accountNumber,
    required this.accountName,
    required this.narration,
    required this.amount,
    required this.fee,
    required this.status,
    required this.sessionId,
    required this.failureReason,
    required this.createdAt,
  });

  factory Transfer.fromJson(Map<String, dynamic> j) => Transfer(
    id: j['id'] as String,
    bankCode: j['bank_code'] as String,
    accountNumber: j['account_number'] as String,
    accountName: j['account_name'] as String,
    narration: j['narration'] as String? ?? '',
    amount: j['amount'] as int,
    fee: j['fee'] as int,
    status: _status(j['status'] as String),
    sessionId: j['session_id'] as String? ?? '',
    failureReason: j['failure_reason'] as String? ?? '',
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final String id;
  final String bankCode;
  final String accountNumber;
  final String accountName;
  final String narration;
  final int amount;
  final int fee;
  final TransferStatus status;
  final String sessionId;
  final String failureReason;
  final DateTime createdAt;

  bool get isFinal => status == TransferStatus.delivered || status == TransferStatus.refunded;
}

enum BillCategory {
  airtime,
  data,
  electricity,
  tv,
  internet,
  education,
  betting,
  water,
  transport,
  government,
  insurance,
}

BillCategory billCategory(String s) => BillCategory.values.where((c) => c.name == s).firstOrNull ?? BillCategory.tv;

class BillPlan {
  BillPlan({required this.code, required this.name, required this.amount});

  factory BillPlan.fromJson(Map<String, dynamic> j) =>
      BillPlan(code: j['code'] as String, name: j['name'] as String, amount: j['amount'] as int);

  final String code;
  final String name;
  final int amount; // kobo
}

/// A network, DisCo, TV, internet, exam or betting provider, with its
/// fixed-price plans (data bundles, TV packages, exam PINs). Airtime,
/// electricity and betting take any amount.
class Biller {
  Biller({
    required this.id,
    required this.name,
    required this.category,
    required this.customerLabel,
    required this.plans,
    required this.minAmount,
    required this.maxAmount,
    this.cashbackBps = 0,
  });

  /// Cashback on one payment is capped at ₦500.
  static const maxCashback = 50000;

  factory Biller.fromJson(Map<String, dynamic> j) => Biller(
    id: j['id'] as String,
    name: j['name'] as String,
    category: billCategory(j['category'] as String),
    customerLabel: j['customer_label'] as String,
    plans: [for (final p in (j['plans'] as List? ?? const [])) BillPlan.fromJson(p as Map<String, dynamic>)],
    minAmount: j['min_amount'] as int? ?? 0,
    maxAmount: j['max_amount'] as int? ?? 0,
    cashbackBps: j['cashback_bps'] as int? ?? 0,
  );

  final String id;
  final String name;
  final BillCategory category;
  final String customerLabel; // "Phone number", "Meter number", "Smartcard number"
  final List<BillPlan> plans;
  final int minAmount;
  final int maxAmount;
  final int cashbackBps; // paid back once the biller confirms

  bool get hasPlans => plans.isNotEmpty;

  /// Paid to a phone number, with no name to check.
  bool get byPhone => customerLabel == 'Phone number';
  bool get needsLookup => !byPhone;

  /// Betting user IDs and plate numbers take letters as well as digits.
  bool get textId => category == BillCategory.betting || customerLabel == 'Plate number';

  int cashback(int amount) => (amount * cashbackBps ~/ 10000).clamp(0, maxCashback);

  /// "2%" or "2.5%".
  String get cashbackRate => '${(cashbackBps / 100).toStringAsFixed(cashbackBps % 100 == 0 ? 0 : 1)}%';
}

enum BillStatus { success, pending, refunded }

class BillPayment {
  BillPayment({
    required this.id,
    required this.billerId,
    required this.billerName,
    required this.category,
    required this.planName,
    required this.customer,
    required this.customerName,
    required this.amount,
    this.cashback = 0,
    this.voucherAmount = 0,
    required this.status,
    required this.token,
    required this.reference,
    required this.failureReason,
    required this.createdAt,
  });

  factory BillPayment.fromJson(Map<String, dynamic> j) => BillPayment(
    id: j['id'] as String,
    billerId: j['biller_id'] as String,
    billerName: j['biller_name'] as String,
    category: billCategory(j['category'] as String),
    planName: j['plan_name'] as String? ?? '',
    customer: j['customer'] as String,
    customerName: j['customer_name'] as String? ?? '',
    amount: j['amount'] as int,
    cashback: j['cashback'] as int? ?? 0,
    voucherAmount: j['voucher_amount'] as int? ?? 0,
    status: switch (j['status'] as String) {
      'success' => BillStatus.success,
      'refunded' => BillStatus.refunded,
      _ => BillStatus.pending,
    },
    token: j['token'] as String? ?? '',
    reference: j['reference'] as String? ?? '',
    failureReason: j['failure_reason'] as String? ?? '',
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final String id;
  final String billerId;
  final String billerName;
  final BillCategory category;
  final String planName;
  final String customer;
  final String customerName;
  final int amount;
  final int cashback; // earned back; 0 if refunded
  final int voucherAmount; // taken off by a voucher; the wallet paid amount - voucherAmount
  final BillStatus status;
  final String token; // electricity token or exam PIN
  final String reference;
  final String failureReason;
  final DateTime createdAt;
}

enum PotKind { goal, locked }

class SavingsTerm {
  SavingsTerm({required this.days, required this.rateBps});

  factory SavingsTerm.fromJson(Map<String, dynamic> j) =>
      SavingsTerm(days: j['days'] as int, rateBps: j['rate_bps'] as int);

  final int days;
  final int rateBps; // expected yearly profit rate, not promised
}

/// Expected (indicative) yearly profit rates shown before saving.
class SavingsRates {
  SavingsRates({required this.goalBps, required this.terms});

  factory SavingsRates.fromJson(Map<String, dynamic> j) => SavingsRates(
    goalBps: j['goal_rate_bps'] as int,
    terms: [for (final t in j['locked_terms'] as List) SavingsTerm.fromJson(t as Map<String, dynamic>)],
  );

  final int goalBps;
  final List<SavingsTerm> terms;
}

class SavingsPot {
  SavingsPot({
    required this.id,
    required this.kind,
    required this.name,
    required this.target,
    required this.lockDays,
    required this.maturesAt,
    required this.balance,
    required this.profitEarned,
    required this.expectedRateBps,
    required this.open,
    required this.createdAt,
    this.profitLastDay = 0,
  });

  factory SavingsPot.fromJson(Map<String, dynamic> j) => SavingsPot(
    id: j['id'] as String,
    kind: j['kind'] == 'locked' ? PotKind.locked : PotKind.goal,
    name: j['name'] as String,
    target: j['target'] as int? ?? 0,
    lockDays: j['lock_days'] as int? ?? 0,
    maturesAt: j['matures_at'] == null ? null : DateTime.parse(j['matures_at'] as String),
    balance: j['balance'] as int,
    profitEarned: j['profit_earned'] as int? ?? 0,
    expectedRateBps: j['expected_rate_bps'] as int? ?? 0,
    open: j['status'] != 'closed',
    createdAt: DateTime.parse(j['created_at'] as String),
    profitLastDay: j['profit_last_day'] as int? ?? 0,
  );

  final String id;
  final PotKind kind;
  final String name;
  final int target;
  final int lockDays;
  final DateTime? maturesAt;
  final int balance;
  final int profitEarned;
  final int expectedRateBps;
  final bool open;
  final DateTime createdAt;
  final int profitLastDay; // goal pots: yesterday's profit share

  bool isMatured(DateTime now) => maturesAt == null || !now.isBefore(maturesAt!);
  double get progress => target <= 0 ? 0 : (balance / target).clamp(0, 1).toDouble();
}

/// Rough profit if the bank's results match the expected rate.
int expectedProfit(int amount, int rateBps, int days) => amount * rateBps * days ~/ (10000 * 365);

/// A phone the customer has signed in on.
class Device {
  Device({
    required this.id,
    required this.name,
    required this.boundAt,
    required this.thisPhone,
    required this.signedIn,
  });

  factory Device.fromJson(Map<String, dynamic> j) => Device(
    id: j['id'] as int,
    name: j['name'] as String? ?? '',
    boundAt: DateTime.parse(j['bound_at'] as String),
    thisPhone: j['this_phone'] as bool? ?? false,
    signedIn: j['signed_in'] as bool? ?? false,
  );

  final int id;
  final String name;
  final DateTime boundAt;
  final bool thisPhone;
  final bool signedIn;
}

/// What a KYC tier allows.
/// Somewhere NIBSS can send a BVN approval code: a phone number or email
/// the customer's bank holds, masked.
class BvnContact {
  BvnContact({required this.mode, required this.to});

  factory BvnContact.fromJson(Map<String, dynamic> j) => BvnContact(mode: j['mode'] as String, to: j['to'] as String);

  /// Such as sms or email.
  final String mode;
  final String to;
}

/// An open BVN approval: where the code can go, where it went, and until
/// when it can be used.
class BvnConsent {
  BvnConsent({required this.id, required this.contacts, required this.expiresAt, this.sentTo = ''});

  factory BvnConsent.fromJson(Map<String, dynamic> j) => BvnConsent(
    id: j['consent_id'] as int,
    contacts: (j['contacts'] as List).map((c) => BvnContact.fromJson(c as Map<String, dynamic>)).toList(),
    sentTo: j['sent_to'] as String? ?? '',
    expiresAt: DateTime.parse(j['expires_at'] as String),
  );

  final int id;
  final List<BvnContact> contacts;
  final String sentTo;
  final DateTime expiresAt;
}

class KycTier {
  KycTier({
    required this.tier,
    required this.dailySend,
    required this.maxBalance,
    required this.needs,
    this.requires = const [],
  });

  factory KycTier.fromJson(Map<String, dynamic> j) => KycTier(
    tier: j['tier'] as int,
    dailySend: j['daily_send'] as int,
    maxBalance: j['max_balance'] as int,
    needs: j['needs'] as String? ?? '',
    requires: [for (final r in (j['requires'] as List?) ?? const []) r as String],
  );

  final int tier;
  final int dailySend; // kobo
  final int maxBalance; // kobo; 0 means no cap
  final String needs;

  /// What this tier needs on top of the one below: id, bvn, nin, address.
  final List<String> requires;
}

class KycStatus {
  KycStatus({
    required this.tier,
    required this.bvnVerified,
    required this.ninVerified,
    required this.tiers,
    this.legalName = '',
    this.address = '',
    this.addressStatus = 'none',
    this.review = 'clear',
    this.triesLeft = 5,
    this.bvnNeedsCode = false,
  });

  factory KycStatus.fromJson(Map<String, dynamic> j) => KycStatus(
    tier: j['tier'] as int,
    bvnVerified: j['bvn_verified'] as bool? ?? false,
    ninVerified: j['nin_verified'] as bool? ?? false,
    tiers: (j['tiers'] as List).map((t) => KycTier.fromJson(t as Map<String, dynamic>)).toList(),
    legalName: j['legal_name'] as String? ?? '',
    address: j['address'] as String? ?? '',
    addressStatus: j['address_status'] as String? ?? 'none',
    review: j['review'] as String? ?? 'clear',
    triesLeft: j['tries_left'] as int? ?? 5,
    bvnNeedsCode: j['bvn_needs_code'] as bool? ?? false,
  );

  final int tier;
  final bool bvnVerified;
  final bool ninVerified;
  final List<KycTier> tiers;

  /// The name on the verified ID, which is also the account name.
  final String legalName;
  final String address;

  /// none, pending, verified or rejected.
  final String addressStatus;

  /// clear, or review while compliance takes a closer look.
  final String review;

  /// Failed checks left today.
  final int triesLeft;

  /// A BVN check needs an approval code from NIBSS first: see
  /// [AvoraApi.startBvnConsent].
  final bool bvnNeedsCode;

  bool get inReview => review != 'clear';

  /// Whether any tier asks for a checked home address.
  bool get usesAddress => tiers.any((t) => t.requires.contains('address'));

  KycTier get limits => tiers.firstWhere((t) => t.tier == tier, orElse: () => tiers.first);
}

class AppNotification {
  AppNotification({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    required this.ref,
    required this.createdAt,
    required this.read,
  });

  factory AppNotification.fromJson(Map<String, dynamic> j) => AppNotification(
    id: j['id'] as int,
    kind: j['kind'] as String,
    title: j['title'] as String,
    body: j['body'] as String? ?? '',
    ref: j['ref'] as String? ?? '',
    createdAt: DateTime.parse(j['created_at'] as String),
    read: j['read_at'] != null,
  );

  final int id;
  final String kind;
  final String title;
  final String body;
  final String ref;
  final DateTime createdAt;
  final bool read;
}

class ReferralSummary {
  ReferralSummary({
    required this.code,
    required this.reward,
    required this.invited,
    required this.rewarded,
    required this.earned,
    required this.joinedWith,
    required this.canAddCode,
  });

  factory ReferralSummary.fromJson(Map<String, dynamic> j) => ReferralSummary(
    code: j['code'] as String,
    reward: j['reward'] as int? ?? 0,
    invited: j['invited'] as int? ?? 0,
    rewarded: j['rewarded'] as int? ?? 0,
    earned: j['earned'] as int? ?? 0,
    joinedWith: j['joined_with'] as String? ?? '',
    canAddCode: j['can_add_code'] as bool? ?? false,
  );

  final String code;
  final int reward; // kobo per verified friend
  final int invited;
  final int rewarded;
  final int earned; // kobo
  final String joinedWith;
  final bool canAddCode;
}

class HelpArticle {
  const HelpArticle({required this.id, required this.topic, required this.title, required this.body});

  factory HelpArticle.fromJson(Map<String, dynamic> j) => HelpArticle(
    id: j['id'] as String,
    topic: j['topic'] as String,
    title: j['title'] as String,
    body: j['body'] as String,
  );

  final String id;
  final String topic;
  final String title;
  final String body;
}

class SupportMessage {
  SupportMessage({required this.id, required this.sender, required this.body, required this.createdAt});

  factory SupportMessage.fromJson(Map<String, dynamic> j) => SupportMessage(
    id: j['id'] as int,
    sender: j['sender'] as String,
    body: j['body'] as String,
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final int id;
  final String sender; // customer, bot or agent
  final String body;
  final DateTime createdAt;

  bool get mine => sender == 'customer';
}

/// My name, tag and account details.
class Profile {
  Profile({required this.name, required this.tag, required this.phone, required this.accountNumber});

  factory Profile.fromJson(Map<String, dynamic> j) => Profile(
    name: j['name'] as String? ?? '',
    tag: j['tag'] as String? ?? '',
    phone: j['phone'] as String? ?? '',
    accountNumber: j['account_number'] as String? ?? '',
  );

  final String name;
  final String tag; // without the @
  final String phone;
  final String accountNumber;
}

/// Another Avora customer, as a payer sees them.
class Person {
  const Person({required this.tag, required this.name, required this.phone});

  factory Person.fromJson(Map<String, dynamic> j) =>
      Person(tag: j['tag'] as String? ?? '', name: j['name'] as String? ?? '', phone: j['phone'] as String? ?? '');

  final String tag;
  final String name;
  final String phone; // masked

  /// What to send to: the tag if they have one, otherwise the phone.
  String get handle => tag.isNotEmpty ? '@$tag' : phone;
}

/// A free, instant transfer between Avora wallets.
class P2PTransfer {
  P2PTransfer({
    required this.id,
    required this.outgoing,
    required this.amount,
    required this.note,
    required this.other,
    required this.createdAt,
  });

  factory P2PTransfer.fromJson(Map<String, dynamic> j) => P2PTransfer(
    id: j['id'] as String,
    outgoing: j['direction'] == 'out',
    amount: j['amount'] as int,
    note: j['note'] as String? ?? '',
    other: Person.fromJson(j['other'] as Map<String, dynamic>),
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final String id;
  final bool outgoing;
  final int amount;
  final String note;
  final Person other;
  final DateTime createdAt;
}

/// Spending categories, in display order, as the backend names them.
const spendCategories = [
  'transfers',
  'avora',
  'cards',
  'airtime',
  'data',
  'electricity',
  'tv',
  'internet',
  'education',
  'betting',
  'water',
  'transport',
  'government',
  'insurance',
  'other',
];

/// The budget for all spending together.
const allSpending = 'all';

class SpendCategory {
  SpendCategory({required this.category, required this.amount, required this.count, required this.budget});

  factory SpendCategory.fromJson(Map<String, dynamic> j) => SpendCategory(
    category: j['category'] as String,
    amount: j['amount'] as int,
    count: j['count'] as int? ?? 0,
    budget: j['budget'] as int? ?? 0,
  );

  final String category;
  final int amount; // kobo, net of refunds
  final int count;
  final int budget; // 0 if none
}

/// One month of money in and out, from the ledger.
class Insights {
  Insights({
    required this.month,
    required this.moneyIn,
    required this.moneyOut,
    required this.saved,
    required this.cashback,
    required this.previousOut,
    required this.budget,
    required this.categories,
    required this.days,
  });

  factory Insights.fromJson(Map<String, dynamic> j) => Insights(
    month: DateTime.parse('${j['month']}-01'),
    moneyIn: j['money_in'] as int,
    moneyOut: j['money_out'] as int,
    saved: j['saved'] as int? ?? 0,
    cashback: j['cashback'] as int? ?? 0,
    previousOut: j['previous_out'] as int? ?? 0,
    budget: j['budget'] as int? ?? 0,
    categories: [
      for (final c in (j['categories'] as List? ?? const [])) SpendCategory.fromJson(c as Map<String, dynamic>),
    ],
    days: [for (final d in (j['days'] as List? ?? const [])) d as int],
  );

  final DateTime month; // the 1st
  final int moneyIn;
  final int moneyOut; // spending, not savings
  final int saved;
  final int cashback;
  final int previousOut;
  final int budget; // all spending, 0 if none
  final List<SpendCategory> categories; // biggest first
  final List<int> days; // spending each day

  int budgetFor(String category) =>
      category == allSpending ? budget : categories.where((c) => c.category == category).firstOrNull?.budget ?? 0;
}

enum CardStatus { active, frozen }

/// A virtual card that spends straight from the wallet.
class VirtualCard {
  VirtualCard({
    required this.id,
    required this.name,
    required this.brand,
    required this.last4,
    required this.expiry,
    required this.status,
    required this.monthlyLimit,
    required this.spentThisMonth,
  });

  factory VirtualCard.fromJson(Map<String, dynamic> j) => VirtualCard(
    id: j['id'] as String,
    name: j['name'] as String,
    brand: j['brand'] as String? ?? 'Verve',
    last4: j['last4'] as String,
    expiry: j['expiry'] as String,
    status: j['status'] == 'frozen' ? CardStatus.frozen : CardStatus.active,
    monthlyLimit: j['monthly_limit'] as int? ?? 0,
    spentThisMonth: j['spent_this_month'] as int? ?? 0,
  );

  final String id;
  final String name;
  final String brand;
  final String last4;
  final String expiry; // MM/YY
  final CardStatus status;
  final int monthlyLimit; // 0 means none
  final int spentThisMonth;

  bool get frozen => status == CardStatus.frozen;
}

/// What's needed to pay online; shown only after the PIN.
class CardDetails {
  CardDetails({required this.number, required this.expiry, required this.cvv, required this.nameOnCard});

  factory CardDetails.fromJson(Map<String, dynamic> j) => CardDetails(
    number: j['number'] as String,
    expiry: j['expiry'] as String,
    cvv: j['cvv'] as String,
    nameOnCard: j['name_on_card'] as String? ?? '',
  );

  final String number;
  final String expiry;
  final String cvv;
  final String nameOnCard;

  /// "5061 9912 3456 7890".
  String get grouped => [for (var i = 0; i < number.length; i += 4) number.substring(i, i + 4)].join(' ');
}

class CardPayment {
  CardPayment({
    required this.id,
    required this.merchant,
    required this.amount,
    required this.approved,
    required this.declineReason,
    required this.createdAt,
  });

  factory CardPayment.fromJson(Map<String, dynamic> j) => CardPayment(
    id: j['id'] as String,
    merchant: j['merchant'] as String,
    amount: j['amount'] as int,
    approved: j['status'] == 'approved',
    declineReason: j['decline_reason'] as String? ?? '',
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final String id;
  final String merchant;
  final int amount;
  final bool approved;
  final String declineReason;
  final DateTime createdAt;
}

/// The list of cards, how many are allowed, and whether test payments can
/// be made.
class CardList {
  CardList({required this.cards, required this.max, required this.sandbox});

  factory CardList.fromJson(Map<String, dynamic> j) => CardList(
    cards: [for (final c in (j['cards'] as List? ?? const [])) VirtualCard.fromJson(c as Map<String, dynamic>)],
    max: j['max'] as int? ?? 3,
    sandbox: j['sandbox'] as bool? ?? false,
  );

  final List<VirtualCard> cards;
  final int max;
  final bool sandbox;
}

/// Saving the change from each payment into a goal pot.
class RoundUp {
  const RoundUp({required this.potId, required this.step, this.percent = 0});

  factory RoundUp.fromJson(Map<String, dynamic> j) => RoundUp(
    potId: j['pot_id'] as String? ?? '',
    step: j['step'] as int? ?? 10000,
    percent: j['percent'] as int? ?? 0,
  );

  final String potId; // '' when off
  final int step; // kobo: 1000, 10000 or 100000; 0 when not rounding up
  final int percent; // spend & save: 0 to 10% of each payment

  bool get on => potId.isNotEmpty;

  /// What a payment of [amount] would save: the change up to the next
  /// [step], plus [percent] of it.
  int extraFor(int amount) {
    if (!on || amount <= 0) return 0;
    var extra = step > 0 && amount % step != 0 ? step - amount % step : 0;
    return extra + amount * percent ~/ 100;
  }
}

/// How often a scheduled payment runs.
enum Frequency {
  once('Once'),
  daily('Every day'),
  weekly('Every week'),
  monthly('Every month');

  const Frequency(this.label);

  final String label;

  static Frequency parse(String s) => values.firstWhere((f) => f.name == s, orElse: () => Frequency.once);

  /// The [n]th run after [start] (the 0th is [start]). Monthly runs keep the
  /// day, or use the month's last day when it is shorter.
  DateTime at(DateTime start, int n) => switch (this) {
    Frequency.once => start,
    Frequency.daily => DateTime(start.year, start.month, start.day + n, start.hour, start.minute, start.second),
    Frequency.weekly => DateTime(start.year, start.month, start.day + 7 * n, start.hour, start.minute, start.second),
    Frequency.monthly => () {
      final m = start.month - 1 + n;
      final y = start.year + m ~/ 12;
      final month = m % 12 + 1;
      final last = DateTime(y, month + 1, 0).day;
      return DateTime(y, month, start.day < last ? start.day : last, start.hour, start.minute, start.second);
    }(),
  };
}

/// What a scheduled payment pays.
enum ScheduleKind {
  avora('Avora', 'To an Avora tag or phone'),
  transfer('Bank', 'To any bank account'),
  bill('Bill', 'Airtime, data, TV or power'),
  savings('Savings', 'Into a goal pot');

  const ScheduleKind(this.label, this.hint);

  final String label;
  final String hint;

  static ScheduleKind parse(String s) => values.firstWhere((k) => k.name == s, orElse: () => ScheduleKind.avora);
}

/// Who or what a scheduled payment goes to. Only the fields its kind needs
/// are set; [accountName] is what the payee was checked as.
class ScheduleTarget {
  const ScheduleTarget({
    this.bankCode = '',
    this.accountNumber = '',
    this.accountName = '',
    this.to = '',
    this.billerId = '',
    this.planCode = '',
    this.customer = '',
    this.potId = '',
  });

  factory ScheduleTarget.fromJson(Map<String, dynamic> j) => ScheduleTarget(
    bankCode: j['bank_code'] as String? ?? '',
    accountNumber: j['account_number'] as String? ?? '',
    accountName: j['account_name'] as String? ?? '',
    to: j['to'] as String? ?? '',
    billerId: j['biller_id'] as String? ?? '',
    planCode: j['plan_code'] as String? ?? '',
    customer: j['customer'] as String? ?? '',
    potId: j['pot_id'] as String? ?? '',
  );

  final String bankCode;
  final String accountNumber;
  final String accountName;
  final String to;
  final String billerId;
  final String planCode;
  final String customer;
  final String potId;

  Map<String, dynamic> toJson() => {
    if (bankCode.isNotEmpty) 'bank_code': bankCode,
    if (accountNumber.isNotEmpty) 'account_number': accountNumber,
    if (to.isNotEmpty) 'to': to,
    if (billerId.isNotEmpty) 'biller_id': billerId,
    if (planCode.isNotEmpty) 'plan_code': planCode,
    if (customer.isNotEmpty) 'customer': customer,
    if (potId.isNotEmpty) 'pot_id': potId,
  };
}

enum ScheduleStatus { active, paused, done, cancelled }

/// A payment that repeats, or happens once on a later date.
class Schedule {
  Schedule({
    required this.id,
    required this.kind,
    required this.name,
    required this.amount,
    required this.frequency,
    required this.startsAt,
    required this.nextRun,
    required this.runs,
    required this.status,
    required this.target,
    this.lastRunAt,
    this.lastOk,
    this.lastMessage = '',
  });

  factory Schedule.fromJson(Map<String, dynamic> j) => Schedule(
    id: j['id'] as String,
    kind: ScheduleKind.parse(j['kind'] as String),
    name: j['name'] as String,
    amount: j['amount'] as int,
    frequency: Frequency.parse(j['frequency'] as String),
    startsAt: DateTime.parse(j['starts_at'] as String),
    nextRun: DateTime.parse(j['next_run'] as String),
    runs: j['runs'] as int? ?? 0,
    status: ScheduleStatus.values.firstWhere((s) => s.name == j['status'], orElse: () => ScheduleStatus.active),
    target: ScheduleTarget.fromJson(j['target'] as Map<String, dynamic>? ?? const {}),
    lastRunAt: j['last_run_at'] == null ? null : DateTime.parse(j['last_run_at'] as String),
    lastOk: j['last_ok'] as bool?,
    lastMessage: j['last_message'] as String? ?? '',
  );

  final String id;
  final ScheduleKind kind;
  final String name;
  final int amount;
  final Frequency frequency;
  final DateTime startsAt;
  final DateTime nextRun;
  final int runs;
  final ScheduleStatus status;
  final ScheduleTarget target;
  final DateTime? lastRunAt;
  final bool? lastOk;
  final String lastMessage;

  bool get active => status == ScheduleStatus.active;
  bool get paused => status == ScheduleStatus.paused;
  bool get done => status == ScheduleStatus.done;

  Schedule copyWith({
    DateTime? nextRun,
    int? runs,
    ScheduleStatus? status,
    DateTime? lastRunAt,
    bool? lastOk,
    String? lastMessage,
  }) => Schedule(
    id: id,
    kind: kind,
    name: name,
    amount: amount,
    frequency: frequency,
    startsAt: startsAt,
    nextRun: nextRun ?? this.nextRun,
    runs: runs ?? this.runs,
    status: status ?? this.status,
    target: target,
    lastRunAt: lastRunAt ?? this.lastRunAt,
    lastOk: lastOk ?? this.lastOk,
    lastMessage: lastMessage ?? this.lastMessage,
  );
}

/// The customer's schedules, and whether they can be run on demand to try
/// them out.
class ScheduleList {
  ScheduleList({required this.schedules, required this.sandbox});

  factory ScheduleList.fromJson(Map<String, dynamic> j) => ScheduleList(
    schedules: [for (final s in (j['schedules'] as List? ?? const [])) Schedule.fromJson(s as Map<String, dynamic>)],
    sandbox: j['sandbox'] as bool? ?? false,
  );

  final List<Schedule> schedules;
  final bool sandbox;
}

enum ShareStatus { pending, paid, declined }

/// One person's part of a split bill.
class SplitShare {
  const SplitShare({
    required this.name,
    required this.tag,
    required this.amount,
    required this.status,
    this.you = false,
  });

  factory SplitShare.fromJson(Map<String, dynamic> j) => SplitShare(
    name: j['name'] as String? ?? '',
    tag: j['tag'] as String? ?? '',
    amount: j['amount'] as int,
    status: ShareStatus.values.firstWhere((s) => s.name == j['status'], orElse: () => ShareStatus.pending),
    you: j['you'] as bool? ?? false,
  );

  final String name;
  final String tag;
  final int amount;
  final ShareStatus status;
  final bool you;

  String get label => name.isNotEmpty ? name : (tag.isNotEmpty ? '@$tag' : 'Avora customer');
}

/// A bill one customer paid and asked others to chip in for.
class SplitBill {
  SplitBill({
    required this.id,
    required this.title,
    required this.total,
    required this.creator,
    required this.mine,
    required this.shares,
    required this.collected,
    required this.createdAt,
  });

  factory SplitBill.fromJson(Map<String, dynamic> j) => SplitBill(
    id: j['id'] as String,
    title: j['title'] as String,
    total: j['total'] as int,
    creator: j['creator'] as String? ?? '',
    mine: j['mine'] as bool? ?? false,
    shares: [for (final s in (j['shares'] as List? ?? const [])) SplitShare.fromJson(s as Map<String, dynamic>)],
    collected: j['collected'] as int? ?? 0,
    createdAt: DateTime.parse(j['created_at'] as String),
  );

  final String id;
  final String title;
  final int total;
  final String creator; // "Name (@tag)"
  final bool mine; // the viewer asked
  final List<SplitShare> shares;
  final int collected;
  final DateTime createdAt;

  /// The viewer's own share when someone else asked them.
  SplitShare? get myShare => shares.where((s) => s.you).firstOrNull;

  /// Asked of the viewer and not answered yet.
  bool get awaitingMe => myShare?.status == ShareStatus.pending;

  /// What was asked of everyone else together.
  int get asked => shares.fold(0, (a, s) => a + s.amount);

  int get pendingCount => shares.where((s) => s.status == ShareStatus.pending).length;
}

/// An account statement for whole days, both included.
class PeriodStatement {
  PeriodStatement({
    required this.accountName,
    required this.accountNumber,
    required this.from,
    required this.to,
    required this.openingBalance,
    required this.moneyIn,
    required this.moneyOut,
    required this.closingBalance,
    required this.lines,
    this.truncated = false,
  });

  factory PeriodStatement.fromJson(Map<String, dynamic> j) => PeriodStatement(
    accountName: j['account_name'] as String? ?? '',
    accountNumber: j['account_number'] as String,
    from: DateTime.parse(j['from'] as String),
    to: DateTime.parse(j['to'] as String),
    openingBalance: j['opening_balance'] as int,
    moneyIn: j['money_in'] as int,
    moneyOut: j['money_out'] as int,
    closingBalance: j['closing_balance'] as int,
    lines: [for (final l in j['lines'] as List) StatementLine.fromJson(l as Map<String, dynamic>)],
    truncated: j['truncated'] as bool? ?? false,
  );

  final String accountName;
  final String accountNumber;
  final DateTime from; // a date, no time
  final DateTime to;
  final int openingBalance;
  final int moneyIn;
  final int moneyOut;
  final int closingBalance;
  final List<StatementLine> lines; // oldest first
  final bool truncated;
}

/// What went wrong with a payment, as the customer picks it.
enum ProblemReason {
  notReceived('not_received', "The money didn't arrive"),
  wrongAmount('wrong_amount', 'The amount is wrong'),
  notMe('not_me', "I didn't make this payment"),
  chargedTwice('charged_twice', 'I was charged twice'),
  wrongAccount('wrong_account', 'I sent it to the wrong account'),
  scam('scam', 'I was scammed'),
  other('other', 'Something else');

  const ProblemReason(this.code, this.label);

  final String code;
  final String label;

  static ProblemReason parse(String code) => values.firstWhere((r) => r.code == code, orElse: () => other);
}

enum ProblemStatus { open, resolved, rejected }

/// A report of a problem with a payment, and the answer once there is one.
class ProblemReport {
  ProblemReport({
    required this.id,
    required this.ref,
    required this.description,
    required this.amount,
    required this.reason,
    required this.details,
    required this.status,
    required this.answer,
    required this.createdAt,
    this.closedAt,
  });

  factory ProblemReport.fromJson(Map<String, dynamic> j) => ProblemReport(
    id: j['id'] as String,
    ref: j['ref'] as String,
    description: j['description'] as String,
    amount: j['amount'] as int,
    reason: ProblemReason.parse(j['reason'] as String),
    details: j['details'] as String? ?? '',
    status: switch (j['status']) {
      'resolved' => ProblemStatus.resolved,
      'rejected' => ProblemStatus.rejected,
      _ => ProblemStatus.open,
    },
    answer: j['answer'] as String? ?? '',
    createdAt: DateTime.parse(j['created_at'] as String),
    closedAt: j['closed_at'] == null ? null : DateTime.parse(j['closed_at'] as String),
  );

  final String id;
  final String ref; // the payment's id
  final String description;
  final int amount; // as on the statement: negative is money out
  final ProblemReason reason;
  final String details;
  final ProblemStatus status;
  final String answer;
  final DateTime createdAt;
  final DateTime? closedAt;
}

enum CircleFrequency {
  weekly('Every week', 'week'),
  monthly('Every month', 'month');

  const CircleFrequency(this.label, this.unit);

  final String label;
  final String unit;

  static CircleFrequency parse(String s) => values.firstWhere((f) => f.name == s, orElse: () => monthly);
}

enum CircleStatus { forming, active, done, cancelled }

enum CircleMemberStatus { invited, joined, declined }

class CircleMember {
  const CircleMember({
    required this.name,
    required this.tag,
    required this.position,
    required this.status,
    this.paid = false,
    this.received = false,
    this.autopay = false,
    this.you = false,
  });

  factory CircleMember.fromJson(Map<String, dynamic> j) => CircleMember(
    name: j['name'] as String? ?? '',
    tag: j['tag'] as String? ?? '',
    position: j['position'] as int? ?? 0,
    status: CircleMemberStatus.values.firstWhere(
      (s) => s.name == j['status'],
      orElse: () => CircleMemberStatus.invited,
    ),
    paid: j['paid'] as bool? ?? false,
    received: j['received'] as bool? ?? false,
    autopay: j['autopay'] as bool? ?? false,
    you: j['you'] as bool? ?? false,
  );

  final String name;
  final String tag;
  final int position; // payout order, from 1
  final CircleMemberStatus status;
  final bool paid; // for the round being collected
  final bool received; // has taken the pot
  final bool autopay;
  final bool you;

  String get label => name.isNotEmpty ? name : (tag.isNotEmpty ? '@$tag' : 'Avora customer');
}

/// A savings circle (ajo, esusu): everyone puts in the same amount each
/// week or month, and each round one member takes the whole pot.
class SavingsCircle {
  SavingsCircle({
    required this.id,
    required this.name,
    required this.amount,
    required this.frequency,
    required this.status,
    required this.round,
    required this.rounds,
    required this.pot,
    required this.collected,
    required this.paidOut,
    required this.payoutTo,
    required this.creator,
    required this.mine,
    required this.myTurn,
    required this.members,
    required this.createdAt,
    this.dueAt,
    this.startedAt,
  });

  factory SavingsCircle.fromJson(Map<String, dynamic> j) => SavingsCircle(
    id: j['id'] as String,
    name: j['name'] as String,
    amount: j['amount'] as int,
    frequency: CircleFrequency.parse(j['frequency'] as String? ?? ''),
    status: CircleStatus.values.firstWhere((s) => s.name == j['status'], orElse: () => CircleStatus.forming),
    round: j['round'] as int? ?? 0,
    rounds: j['rounds'] as int? ?? 0,
    pot: j['pot'] as int? ?? 0,
    collected: j['collected'] as int? ?? 0,
    paidOut: j['paid_out'] as int? ?? 0,
    payoutTo: j['payout_to'] as String? ?? '',
    creator: j['creator'] as String? ?? '',
    mine: j['mine'] as bool? ?? false,
    myTurn: j['my_turn'] as int? ?? 0,
    members: [for (final m in (j['members'] as List? ?? const [])) CircleMember.fromJson(m as Map<String, dynamic>)],
    createdAt: DateTime.parse(j['created_at'] as String),
    dueAt: j['due_at'] == null ? null : DateTime.parse(j['due_at'] as String),
    startedAt: j['started_at'] == null ? null : DateTime.parse(j['started_at'] as String),
  );

  final String id;
  final String name;
  final int amount; // each member, each round
  final CircleFrequency frequency;
  final CircleStatus status;
  final int round; // being collected; 0 until it starts
  final int rounds;
  final int pot; // each payout
  final int collected; // this round so far
  final int paidOut;
  final String payoutTo; // this round's member, "Name (@tag)"
  final String creator;
  final bool mine; // the viewer started it
  final int myTurn; // the viewer's round, 0 if they haven't joined
  final List<CircleMember> members; // in payout order
  final DateTime createdAt;
  final DateTime? dueAt;
  final DateTime? startedAt;

  CircleMember? get me => members.where((m) => m.you).firstOrNull;

  List<CircleMember> get joined => members.where((m) => m.status == CircleMemberStatus.joined).toList();

  /// The viewer has an invitation to answer.
  bool get invited => status == CircleStatus.forming && me?.status == CircleMemberStatus.invited;

  /// The viewer still owes this round's contribution.
  bool get owing => status == CircleStatus.active && myTurn > 0 && !(me?.paid ?? true);
}

/// Money Avora paid the customer: cashback, savings profit and invite
/// rewards.
class Earnings {
  const Earnings({
    required this.today,
    required this.month,
    required this.allTime,
    required this.bySource,
    required this.monthBy,
  });

  factory Earnings.fromJson(Map<String, dynamic> j) => Earnings(
    today: j['today'] as int? ?? 0,
    month: j['month'] as int? ?? 0,
    allTime: j['all_time'] as int? ?? 0,
    bySource: {for (final e in ((j['by_source'] as Map?) ?? const {}).entries) e.key as String: e.value as int},
    monthBy: {for (final e in ((j['month_by'] as Map?) ?? const {}).entries) e.key as String: e.value as int},
  );

  final int today;
  final int month;
  final int allTime;
  final Map<String, int> bySource; // cashback, profit, referrals, rewards
  final Map<String, int> monthBy;
}

/// What a check-in day or a reward task pays: cash into the balance, or a
/// voucher off a bill.
class RewardPrize {
  const RewardPrize({this.cash = 0, this.voucher = 0, this.category, this.minSpend = 0});

  factory RewardPrize.fromJson(Map<String, dynamic> j) => RewardPrize(
    cash: j['cash'] as int? ?? 0,
    voucher: j['voucher'] as int? ?? 0,
    category: _category(j['category'] as String?),
    minSpend: j['min_spend'] as int? ?? 0,
  );

  final int cash;
  final int voucher;
  final BillCategory? category; // null: any bill but betting
  final int minSpend;

  int get value => cash + voucher;
}

BillCategory? _category(String? c) => c == null || c.isEmpty ? null : billCategory(c);

/// Money off a bill.
class Voucher {
  const Voucher({
    required this.id,
    required this.category,
    required this.amount,
    required this.minSpend,
    required this.source,
    required this.expiresAt,
  });

  factory Voucher.fromJson(Map<String, dynamic> j) => Voucher(
    id: j['id'] as String,
    category: _category(j['category'] as String?),
    amount: j['amount'] as int,
    minSpend: j['min_spend'] as int? ?? 0,
    source: j['source'] as String? ?? '',
    expiresAt: DateTime.parse(j['expires_at'] as String),
  );

  final String id;
  final BillCategory? category; // null: any bill but betting
  final int amount;
  final int minSpend;
  final String source;
  final DateTime expiresAt;

  /// Whether it can pay part of a [amount] bill in [c].
  bool fits(BillCategory c, int amount) =>
      c != BillCategory.betting && (category == null || category == c) && amount >= minSpend && amount > 100;

  /// What it takes off a [amount] bill: the bill always costs at least ₦1.
  int off(int amount) => amount - 100 < this.amount ? amount - 100 : this.amount;
}

class RewardTask {
  const RewardTask({
    required this.id,
    required this.title,
    required this.prize,
    this.done = false,
    this.claimed = false,
  });

  factory RewardTask.fromJson(Map<String, dynamic> j) => RewardTask(
    id: j['id'] as String,
    title: j['title'] as String,
    prize: RewardPrize.fromJson(j['prize'] as Map<String, dynamic>),
    done: j['done'] as bool? ?? false,
    claimed: j['claimed'] as bool? ?? false,
  );

  final String id;
  final String title;
  final RewardPrize prize;
  final bool done;
  final bool claimed;
}

/// Everything the Rewards tab shows.
class RewardsSummary {
  const RewardsSummary({
    required this.streak,
    required this.checkedInToday,
    required this.checkinPrizes,
    required this.vouchers,
    required this.tasks,
    required this.cashbackMonth,
    required this.rewardsMonth,
    this.paused = false,
  });

  factory RewardsSummary.fromJson(Map<String, dynamic> j) => RewardsSummary(
    streak: j['streak'] as int? ?? 0,
    checkedInToday: j['checked_in_today'] as bool? ?? false,
    checkinPrizes: [
      for (final p in (j['checkin_prizes'] as List? ?? const [])) RewardPrize.fromJson(p as Map<String, dynamic>),
    ],
    vouchers: [for (final v in (j['vouchers'] as List? ?? const [])) Voucher.fromJson(v as Map<String, dynamic>)],
    tasks: [for (final t in (j['tasks'] as List? ?? const [])) RewardTask.fromJson(t as Map<String, dynamic>)],
    cashbackMonth: j['cashback_month'] as int? ?? 0,
    rewardsMonth: j['rewards_month'] as int? ?? 0,
    paused: j['paused'] as bool? ?? false,
  );

  /// Prizes are off for now, or this month's rewards budget is spent.
  final bool paused;

  final int streak; // days in a row, 0 to 7
  final bool checkedInToday;
  final List<RewardPrize> checkinPrizes; // days 1 to 7
  final List<Voucher> vouchers;
  final List<RewardTask> tasks;
  final int cashbackMonth;
  final int rewardsMonth;

  /// The prize the next check-in pays.
  RewardPrize get nextPrize => checkinPrizes[checkedInToday ? streak % 7 : streak % 7];
}

/// Each evening, wallet money above [keep] moves into a goal pot.
class AutoSave {
  const AutoSave({this.potId = '', this.keep = 0});

  factory AutoSave.fromJson(Map<String, dynamic> j) =>
      AutoSave(potId: j['pot_id'] as String? ?? '', keep: j['keep'] as int? ?? 0);

  final String potId; // '' when off
  final int keep;

  bool get on => potId.isNotEmpty;

  /// The smallest sweep: less than this stays in the wallet.
  static const minSweep = 10000;
}
