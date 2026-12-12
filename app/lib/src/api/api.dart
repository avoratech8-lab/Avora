import 'models.dart';

/// Everything the app asks of the backend. [HttpAvoraApi] talks to the real
/// server; [DemoAvoraApi] runs in memory so the app can be tried with no
/// server and no real money.
abstract class AvoraApi {
  bool get isDemo;

  /// Texts a code to [phone] and returns the challenge id.
  Future<String> startOtp(String phone);

  /// Signs up (choosing [pin]) or signs in (checking [pin]).
  Future<Session> verify({required String challengeId, required String code, required String pin});

  Future<Wallet> wallet();
  Future<List<StatementLine>> statement();
  Future<String> nameEnquiry({required String bankCode, required String accountNumber});
  Future<Quote> quote(int amount);
  Future<Transfer> send({
    required String bankCode,
    required String accountNumber,
    required int amount,
    required String narration,
    required String pin,
    required String idempotencyKey,
  });
  Future<Transfer> transfer(String id);

  /// Networks, DisCos and TV providers.
  Future<List<Biller>> billers();

  /// The name on a meter or smartcard, so the customer can check it.
  Future<String> validateBillCustomer({required String billerId, required String customer});

  Future<BillPayment> payBill({
    required String billerId,
    String? planCode,
    required String customer,
    required int amount,
    required String pin,
    required String idempotencyKey,
    String? voucherId,
  });
  Future<BillPayment> billPayment(String id);

  Future<(List<SavingsPot>, SavingsRates)> savings();
  Future<SavingsPot> createPot({
    required PotKind kind,
    required String name,
    int target = 0,
    int lockDays = 0,
    int amount = 0,
    required String idempotencyKey,
  });
  Future<SavingsPot> depositToPot(String id, int amount, {required String idempotencyKey});

  /// Takes [amount] out of a goal pot, or everything out of a locked plan
  /// (which must have matured unless [breakEarly]).
  Future<SavingsPot> withdrawFromPot(
    String id, {
    int amount = 0,
    bool breakEarly = false,
    required String idempotencyKey,
  });

  /// Changes the PIN; other phones are signed out.
  Future<void> changePin({required String oldPin, required String newPin});

  /// Checks the PIN without moving money, to unlock the app.
  Future<void> verifyPin(String pin);

  Future<List<Device>> devices();
  Future<void> removeDevice(int id);

  Future<KycStatus> kycStatus();

  /// Verifies a BVN or NIN ([kind] is 'bvn' or 'nin') to raise the tier.
  /// [dateOfBirth] (YYYY-MM-DD) must match the record, and [consent] says
  /// the customer agreed to the check.
  ///
  /// When [KycStatus.bvnNeedsCode] is set, a BVN also needs [consentId] from
  /// [startBvnConsent] and the [code] NIBSS sent after [sendBvnCode].
  Future<KycStatus> verifyKyc({
    required String kind,
    required String number,
    String dateOfBirth = '',
    bool consent = true,
    int? consentId,
    String code = '',
  });

  /// Starts NIBSS's approval step for a BVN and lists where the code can go.
  Future<BvnConsent> startBvnConsent({required String number, required String dateOfBirth, bool consent = true});

  /// Sends (or resends) the approval code to one of the consent's contacts.
  Future<BvnConsent> sendBvnCode(int consentId, String mode);

  /// Sends a home address to be checked, for tiers that need one.
  Future<KycStatus> submitAddress(String address);

  /// The latest notifications and how many are unread.
  Future<(List<AppNotification>, int)> notifications();
  Future<void> markNotificationsRead();

  Future<Profile> profile();

  /// Sets my name and/or @tag; empty values are left as they are.
  Future<Profile> updateProfile({String name = '', String tag = ''});

  /// Finds an Avora customer by @tag or phone number.
  Future<Person> findPerson(String query);

  /// Sends money to another Avora customer: free and instant.
  Future<P2PTransfer> sendToAvora({
    required String to,
    required int amount,
    required String note,
    required String pin,
    required String idempotencyKey,
  });
  Future<P2PTransfer> p2pTransfer(String id);

  /// Money in and out for the month holding [month] (this month if null).
  Future<Insights> insights({DateTime? month});

  /// Monthly budgets by category ([allSpending] for everything).
  Future<Map<String, int>> budgets();

  /// Sets a monthly budget; 0 removes it.
  Future<Map<String, int>> setBudget(String category, int amount);

  Future<CardList> cards();
  Future<VirtualCard> createCard(String name);
  Future<VirtualCard> freezeCard(String id, bool frozen);

  /// Caps what a card can spend each month; 0 removes the cap.
  Future<VirtualCard> setCardLimit(String id, int amount);
  Future<CardDetails> cardDetails(String id, String pin);
  Future<void> closeCard(String id, String pin);
  Future<List<CardPayment>> cardPayments(String id);

  /// Sandbox only: pays a test merchant with the card, as if online.
  Future<CardPayment> testCardPayment(String id, {required String merchant, required int amount, required String key});

  Future<RoundUp> roundUp();

  /// The nightly sweep of spare wallet money into a goal pot.
  Future<AutoSave> autoSave();

  /// Turns auto-save on into [potId], keeping [keep] in the wallet, or off
  /// when [potId] is empty.
  Future<AutoSave> setAutoSave({required String potId, required int keep});

  /// Turns round-ups and spend & save on into a goal pot, or both off when
  /// [potId] is ''. A [step] of 0 saves only the [percent].
  Future<RoundUp> setRoundUp({required String potId, required int step, int percent = 0});

  Future<ScheduleList> schedules();

  /// Sets up a payment; the payee is checked now, with the PIN, so each run
  /// goes ahead without asking.
  Future<Schedule> createSchedule({
    required ScheduleKind kind,
    required String name,
    required int amount,
    required Frequency frequency,
    required DateTime startsAt,
    required ScheduleTarget target,
    required String pin,
  });
  Future<Schedule> pauseSchedule(String id, bool paused);
  Future<void> cancelSchedule(String id);

  /// Sandbox only: runs a schedule now, as if its date had come.
  Future<Schedule> runScheduleNow(String id);

  Future<List<SplitBill>> splits();
  Future<SplitBill> split(String id);

  /// Asks each person in [people] (@tag or phone, and their share) to chip
  /// in for a bill of [total].
  Future<SplitBill> createSplit({required String title, required int total, required List<(String, int)> people});

  /// Pays the viewer's share to whoever asked.
  Future<SplitBill> paySplit(String id, String pin);
  Future<SplitBill> declineSplit(String id);

  Future<List<SavingsCircle>> circles();
  Future<SavingsCircle> circle(String id);

  /// Starts a circle with me first and invites [people] (@tag or phone) in
  /// the payout order given.
  Future<SavingsCircle> createCircle({
    required String name,
    required int amount,
    required CircleFrequency frequency,
    required List<String> people,
  });

  /// Joins a circle I was invited to; [autopay] pays each round on its date.
  Future<SavingsCircle> joinCircle(String id, {required String pin, bool autopay = false});
  Future<SavingsCircle> declineCircle(String id);

  /// Begins round 1 with everyone who has joined. Only whoever started it.
  Future<SavingsCircle> startCircle(String id);

  /// Ends a circle that hasn't started. Only whoever started it.
  Future<void> cancelCircle(String id);
  Future<SavingsCircle> setCircleAutopay(String id, {required bool on, String pin = ''});

  /// Puts in my share for the current round.
  Future<SavingsCircle> payCircle(String id, String pin);

  /// What Avora has paid me: cashback, savings profit and invite rewards.
  Future<Earnings> earnings();

  /// The Rewards tab: check-in streak, vouchers, tasks and this month's totals.
  Future<RewardsSummary> rewards();

  /// Today's check-in. Throws `checked_in` if it's already done.
  Future<(RewardsSummary, RewardPrize)> checkIn();

  /// Pays a finished task's reward, once.
  Future<(RewardsSummary, RewardPrize)> claimRewardTask(String id);

  Future<ReferralSummary> referrals();

  /// Records the invite code this customer joined with.
  Future<ReferralSummary> joinReferral(String code);

  Future<List<HelpArticle>> helpArticles();
  Future<List<SupportMessage>> supportMessages();

  /// Sends a chat message; the reply comes back with the conversation.
  Future<List<SupportMessage>> sendSupportMessage(String body);

  /// Whether the customer has frozen their account.
  Future<bool> frozen();

  /// Stops all money leaving the account at once and signs out other
  /// phones. Money can still come in.
  Future<void> freeze();

  /// Lets money leave the account again; needs the PIN.
  Future<void> unfreeze(String pin);

  /// A statement for the days [from] to [to], both included.
  Future<PeriodStatement> periodStatement({required DateTime from, required DateTime to});

  /// Reports a problem with the payment [ref] on my statement.
  Future<ProblemReport> reportProblem({required String ref, required ProblemReason reason, String details = ''});

  /// My reports, newest first.
  Future<List<ProblemReport>> problemReports();

  Future<void> logout();
}

class ApiException implements Exception {
  ApiException(this.code, this.message, {this.status = 0});

  final String code;
  final String message; // safe to show the customer
  final int status;

  bool get isUnauthorized => code == 'unauthorized';

  @override
  String toString() => 'ApiException($code, $status): $message';
}
