import 'package:flutter/material.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';
import 'bills_screens.dart';
import 'circle_screens.dart';
import 'earnings_screen.dart';
import 'limits_screen.dart';
import 'profile_screen.dart';
import 'shell_screen.dart';

/// Small buttons for list rows; the theme's are full width.
final compact = ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(64, 36)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14)),
  visualDensity: VisualDensity.compact,
);

String _naira(int kobo) => formatNaira(kobo).replaceAll('.00', '');

/// What a prize is, in a few words: "₦20" or "₦200 data voucher".
String prizeLabel(RewardPrize p) {
  if (p.voucher > 0) return '${_naira(p.voucher)} ${p.category == null ? 'bill' : p.category!.name} voucher';
  return _naira(p.cash);
}

/// Rewards: cashback, a daily check-in streak, vouchers and bonuses for
/// trying Avora. All of it real money.
class RewardsTab extends StatefulWidget {
  const RewardsTab({super.key, required this.shell});

  final ShellScreenState shell;

  @override
  State<RewardsTab> createState() => RewardsTabState();
}

class RewardsTabState extends State<RewardsTab> {
  RewardsSummary? _r;
  Map<BillCategory, int> _rates = const {};
  Object? _error;
  bool _busy = false;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    refresh();
  }

  Future<void> refresh() async {
    final api = AppScope.of(context).api;
    try {
      final (r, billers) = await (api.rewards(), api.billers()).wait;
      final rates = <BillCategory, int>{};
      for (final b in billers) {
        if (b.cashbackBps > (rates[b.category] ?? 0)) rates[b.category] = b.cashbackBps;
      }
      if (!mounted) return;
      setState(() {
        _r = r;
        _rates = rates;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _win(Future<(RewardsSummary, RewardPrize)> Function() call) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final (r, prize) = await call();
      if (!mounted) return;
      setState(() => _r = r);
      showMessage(
        context,
        prize.voucher > 0 ? 'You got a ${prizeLabel(prize)}' : 'You got ${_naira(prize.cash)} in your balance',
      );
      widget.shell.refresh();
    } on ApiException catch (e) {
      if (mounted) showMessage(context, e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _go(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    await refresh();
    await widget.shell.refresh();
  }

  void _task(RewardTask t) {
    switch (t.id) {
      case 'tag':
        _go(ProfileScreen(initial: widget.shell.profile));
      case 'first_bill':
        _go(const BillerScreen(category: BillCategory.airtime));
      case 'spend_save':
        widget.shell.showTab(ShellScreenState.savingsTab);
      case 'verify':
        _go(const LimitsScreen());
      case 'circle':
        _go(const CirclesScreen());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final r = _r;
    return SafeArea(
      bottom: false,
      child: RefreshIndicator(
        onRefresh: refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          children: [
            Text('Rewards', style: theme.textTheme.headlineSmall),
            const SizedBox(height: 4),
            Text(
              'Cash and vouchers, never points.',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            if (r == null)
              Padding(
                padding: const EdgeInsets.only(top: 80),
                child: Center(
                  child: _error == null
                      ? const CircularProgressIndicator()
                      : TextButton(onPressed: refresh, child: const Text("Couldn't load rewards. Try again")),
                ),
              )
            else ...[
              _Hero(r: r, onTap: () => _go(const EarningsScreen())),
              const SizedBox(height: 16),
              _CheckIn(r: r, busy: _busy, onCheckIn: () => _win(AppScope.of(context).api.checkIn)),
              if (r.vouchers.isNotEmpty) ...[
                const SizedBox(height: 24),
                Text('Your vouchers', style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                for (final v in r.vouchers)
                  _VoucherCard(
                    v: v,
                    onUse: () => _go(BillerScreen(category: v.category ?? BillCategory.airtime)),
                  ),
              ],
              const SizedBox(height: 24),
              Text('Earn more', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Card(
                child: Column(
                  children: [
                    for (final t in r.tasks)
                      ListTile(
                        key: Key('task-${t.id}'),
                        leading: Icon(
                          t.claimed ? Icons.check_circle_rounded : Icons.stars_rounded,
                          color: t.claimed ? theme.colorScheme.outline : Brand.orange,
                        ),
                        title: Text(t.title),
                        subtitle: Text(prizeLabel(t.prize)),
                        trailing: t.claimed
                            ? Text('Claimed', style: theme.textTheme.labelMedium)
                            : t.done
                            ? FilledButton(
                                key: Key('claim-task-${t.id}'),
                                style: compact,
                                onPressed: _busy
                                    ? null
                                    : () => _win(() => AppScope.of(context).api.claimRewardTask(t.id)),
                                child: const Text('Claim'),
                              )
                            : OutlinedButton(style: compact, onPressed: () => _task(t), child: const Text('Go')),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Text('Cashback on every bill', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                'Paid to your balance the moment the bill goes through, up to ${_naira(Biller.maxCashback)} a time.',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              Card(
                child: Column(
                  children: [
                    for (final c in BillCategory.values)
                      if ((_rates[c] ?? 0) > 0)
                        ListTile(
                          key: Key('rate-${c.name}'),
                          title: Text(categoryTitle(c)),
                          trailing: CashbackPill(text: 'up to ${_pct(_rates[c]!)}'),
                          onTap: () => _go(BillerScreen(category: c)),
                        ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _pct(int bps) => '${(bps / 100).toStringAsFixed(bps % 100 == 0 ? 0 : 1)}%';

class _Hero extends StatelessWidget {
  const _Hero({required this.r, required this.onTap});

  final RewardsSummary r;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final white70 = theme.textTheme.bodySmall?.copyWith(color: Colors.white70);
    Widget stat(String label, String value, Key key) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: white70),
          Text(
            value,
            key: key,
            style: theme.textTheme.titleMedium?.copyWith(color: Colors.white),
          ),
        ],
      ),
    );
    return InkWell(
      key: const Key('rewards-hero'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: Ink(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Avora paid you this month', style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white70)),
            Text(
              formatNaira(r.cashbackMonth + r.rewardsMonth),
              key: const Key('rewards-total'),
              style: theme.textTheme.headlineMedium?.copyWith(color: Colors.white),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                stat('Cashback', formatNaira(r.cashbackMonth), const Key('rewards-cashback')),
                stat('Rewards', formatNaira(r.rewardsMonth), const Key('rewards-rewards')),
                stat('Vouchers', '${r.vouchers.length}', const Key('rewards-vouchers')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Seven days in a row, cash every day and a voucher on day 7.
class _CheckIn extends StatelessWidget {
  const _CheckIn({required this.r, required this.busy, required this.onCheckIn});

  final RewardsSummary r;
  final bool busy;
  final VoidCallback onCheckIn;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final next = r.nextPrize;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text('Daily check-in', style: theme.textTheme.titleMedium)),
                Text(
                  r.streak == 0 ? 'Start a streak' : '${r.streak}-day streak',
                  key: const Key('streak'),
                  style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                for (var i = 0; i < r.checkinPrizes.length; i++)
                  Expanded(
                    child: Column(
                      children: [
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i < r.streak ? theme.colorScheme.primary : Brand.orange.withValues(alpha: 0.18),
                          ),
                          child: Center(
                            child: i < r.streak
                                ? const Icon(Icons.check_rounded, size: 18, color: Colors.white)
                                : r.checkinPrizes[i].voucher > 0
                                ? Icon(Icons.card_giftcard_rounded, size: 18, color: theme.colorScheme.primary)
                                : Text(
                                    _naira(r.checkinPrizes[i].cash).replaceAll('₦', ''),
                                    style: theme.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text('Day ${i + 1}', style: theme.textTheme.labelSmall),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('checkin'),
                onPressed: r.checkedInToday || r.paused || busy ? null : onCheckIn,
                child: Text(
                  r.paused
                      ? 'Check-in prizes are paused. Back next month'
                      : r.checkedInToday
                      ? 'Come back tomorrow for ${prizeLabel(next)}'
                      : 'Check in and get ${prizeLabel(next)}',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VoucherCard extends StatelessWidget {
  const _VoucherCard({required this.v, required this.onUse});

  final Voucher v;
  final VoidCallback onUse;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final days = v.expiresAt.difference(DateTime.now()).inDays;
    final on = switch (v.category) {
      null => 'any bill',
      BillCategory.tv => 'TV',
      final c => c.name,
    };
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      key: Key('voucher-card-${v.id}'),
      child: ListTile(
        leading: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(color: Brand.orange, borderRadius: BorderRadius.circular(12)),
          child: Center(
            child: Text(_naira(v.amount), style: theme.textTheme.labelLarge?.copyWith(color: Brand.navy)),
          ),
        ),
        title: Text('${_naira(v.amount)} off $on'),
        subtitle: Text(
          [
            if (v.minSpend > 0) 'On ${_naira(v.minSpend)} or more',
            days <= 0 ? 'Expires today' : 'Expires in $days days',
          ].join(' · '),
        ),
        trailing: OutlinedButton(style: compact, onPressed: onUse, child: const Text('Use')),
      ),
    );
  }
}
