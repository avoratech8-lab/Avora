import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../banks.dart';
import '../dates.dart';
import '../money.dart';
import '../recipients.dart';
import '../ui/theme.dart';
import '../ui/transaction_tile.dart';
import '../ui/widgets.dart';
import 'all_services_screen.dart';
import 'avora_pay_screens.dart';
import 'bills_screens.dart';
import 'bulk_airtime_screen.dart';
import 'earnings_screen.dart';
import 'notifications_screen.dart';
import 'profile_screen.dart';
import 'rewards_tab.dart' show compact;
import 'open_line.dart';
import 'receive_sheet.dart';
import 'send_screen.dart';
import 'shell_screen.dart';
import 'tap_screens.dart';

class HomeTab extends StatefulWidget {
  const HomeTab({super.key, required this.shell});

  final ShellScreenState shell;

  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  ShellScreenState get shell => widget.shell;
  Map<BillCategory, int> _rates = const {};

  @override
  void initState() {
    super.initState();
    // The best cashback rate in each category, for the badges.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      AppScope.of(context).api.billers().then((all) {
        final rates = <BillCategory, int>{};
        for (final b in all) {
          if (b.cashbackBps > (rates[b.category] ?? 0)) rates[b.category] = b.cashbackBps;
        }
        if (mounted) setState(() => _rates = rates);
      }, onError: (_) {});
    });
  }

  String? _badge(BillCategory c) {
    final bps = _rates[c] ?? 0;
    return bps == 0 ? null : '${(bps / 100).toStringAsFixed(bps % 100 == 0 ? 0 : 1)}%';
  }

  Future<void> _go(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    await shell.refresh();
  }

  void _bills(BillCategory c) => _go(BillerScreen(category: c));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final wallet = shell.wallet;
    final recipients = AppScope.of(context).recipients;
    return SafeArea(
      bottom: false,
      child: RefreshIndicator(
        onRefresh: shell.refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          children: [
            Row(
              children: [
                const LogoMark(size: 40),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        greeting(),
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                      Text('Welcome back', style: theme.textTheme.titleMedium),
                    ],
                  ),
                ),
                IconButton.filledTonal(
                  key: const Key('tap'),
                  tooltip: 'Tap to pay',
                  onPressed: () => _go(const TapToPayScreen()),
                  icon: const Icon(Icons.contactless_rounded),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  key: const Key('scan'),
                  tooltip: 'Scan to pay',
                  onPressed: () => _go(const ScanScreen()),
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  key: const Key('bell'),
                  tooltip: 'Notifications',
                  onPressed: () => _go(const NotificationsScreen()),
                  icon: Badge(
                    isLabelVisible: shell.unread > 0,
                    label: Text('${shell.unread > 9 ? '9+' : shell.unread}'),
                    backgroundColor: Brand.danger,
                    child: const Icon(Icons.notifications_none_rounded),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            if (shell.loading)
              const _CardSkeleton()
            else if (wallet == null)
              _LoadError(onRetry: shell.refresh)
            else
              ListenableBuilder(
                listenable: AppScope.of(context).preferences,
                builder: (context, _) => _BalanceCard(
                  wallet: wallet,
                  hidden: AppScope.of(context).preferences.hideBalance,
                  onToggle: () {
                    final prefs = AppScope.of(context).preferences;
                    prefs.setHideBalance(!prefs.hideBalance);
                  },
                  onAdd: () => showReceiveSheet(context, wallet.accountNumber, tag: shell.profile?.tag ?? ''),
                  onSend: () => _go(const SendScreen()),
                ),
              ),
            if (wallet != null) ...[
              const SizedBox(height: 12),
              _EarnedStrip(
                key: ValueKey('${wallet.balance}:${shell.lines.length}'),
                onTap: () => _go(const EarningsScreen()),
              ),
              const SizedBox(height: 10),
              _CheckInStrip(
                key: ValueKey('checkin:${wallet.balance}:${shell.lines.length}'),
                onOpen: () => shell.showTab(ShellScreenState.rewardsTab),
                onCheckedIn: shell.refresh,
              ),
            ],
            const SizedBox(height: 24),
            _QuickActions(
              actions: [
                _Action('To Avora', Icons.bolt_rounded, () => _go(const AvoraPayScreen())),
                _Action('To bank', Icons.account_balance_outlined, () => _go(const SendScreen())),
                _Action(
                  'Airtime',
                  Icons.phone_android_rounded,
                  () => _bills(BillCategory.airtime),
                  badge: _badge(BillCategory.airtime),
                ),
                _Action('Data', Icons.wifi_rounded, () => _bills(BillCategory.data), badge: _badge(BillCategory.data)),
                _Action('Electricity', Icons.lightbulb_outline_rounded, () => _bills(BillCategory.electricity)),
                _Action('TV', Icons.tv_rounded, () => _bills(BillCategory.tv)),
                _Action('Betting', Icons.sports_soccer_rounded, () => _bills(BillCategory.betting)),
                _Action(
                  'More',
                  Icons.grid_view_rounded,
                  () => _go(AllServicesScreen(accountNumber: wallet?.accountNumber, tag: shell.profile?.tag ?? '')),
                ),
              ],
            ),
            ListenableBuilder(
              listenable: recipients,
              builder: (context, _) => recipients.items.isEmpty
                  ? const SizedBox.shrink()
                  : _SendAgain(
                      items: recipients.items,
                      onTap: (r) => _go(
                        r.bankCode == avoraBank
                            ? AmountScreen(
                                person: Person(
                                  tag: r.accountNumber.startsWith('@') ? r.accountNumber.substring(1) : '',
                                  name: r.accountName,
                                  phone: '',
                                ),
                                to: r.accountNumber,
                              )
                            : SendScreen(recipient: r),
                      ),
                    ),
            ),
            if (shell.profile != null && shell.profile!.tag.isEmpty) ...[
              const SizedBox(height: 16),
              _ClaimTag(onTap: () => _go(ProfileScreen(initial: shell.profile))),
            ],
            const SizedBox(height: 16),
            _Discover(
              cards: [
                _Promo(
                  'Up to 6% back on airtime and data',
                  'Plus a daily check-in streak and vouchers off your bills.',
                  Icons.card_giftcard_rounded,
                  const [Color(0xFFFF8A1F), Color(0xFFE8590C)],
                  () => shell.showTab(ShellScreenState.rewardsTab),
                ),
                _Promo(
                  'Savings that grow every day',
                  'Profit added daily to goal pots. Take it out any time.',
                  Icons.trending_up_rounded,
                  const [Color(0xFF0F766E), Color(0xFF115E59)],
                  () => shell.showTab(ShellScreenState.savingsTab),
                ),
                _Promo(
                  'Airtime for the whole family',
                  'Up to 10 numbers, any network, one PIN.',
                  Icons.groups_rounded,
                  const [Color(0xFF7C3AED), Color(0xFF5B21B6)],
                  () => _go(const BulkAirtimeScreen()),
                ),
                _Promo(
                  'Your money never gets lost',
                  'If a transfer or bill fails, we refund you automatically, fee included.',
                  Icons.verified_user_rounded,
                  const [Color(0xFF1C7BF2), Color(0xFF071A52)],
                  null,
                ),
              ],
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(child: Text('Recent activity', style: theme.textTheme.titleMedium)),
                TextButton(key: const Key('see-all'), onPressed: shell.openActivity, child: const Text('See all')),
              ],
            ),
            if (!shell.loading && shell.lines.isEmpty)
              const _Empty()
            else
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Column(
                    children: [
                      for (final line in shell.lines.take(5))
                        TransactionTile(line: line, onTap: opener(context, line, shell.refresh)),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// "Avora paid you ₦X this month": cashback, savings profit and invite
/// rewards, in one line under the balance.
class _EarnedStrip extends StatefulWidget {
  const _EarnedStrip({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  State<_EarnedStrip> createState() => _EarnedStripState();
}

class _EarnedStripState extends State<_EarnedStrip> {
  Earnings? _e;
  bool _loading = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_e != null || _loading) return;
    _loading = true;
    AppScope.of(context).api.earnings().then((e) {
      if (mounted) setState(() => _e = e);
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final e = _e;
    if (e == null) return const SizedBox(height: 48);
    final text = e.allTime == 0
        ? 'Get up to 6% back on airtime and data, in cash'
        : 'Avora paid you ${formatNaira(e.month)} this month';
    return Material(
      color: Brand.orange.withValues(alpha: 0.18),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        key: const Key('earned-strip'),
        borderRadius: BorderRadius.circular(14),
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(Icons.savings_outlined, size: 20, color: theme.colorScheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(text, style: theme.textTheme.bodyMedium),
                    if (e.today > 0)
                      Text(
                        '+${formatNaira(e.today)} today',
                        style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary),
                      ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ),
    );
  }
}

/// Today's check-in, one tap from Home: the streak and what today pays.
class _CheckInStrip extends StatefulWidget {
  const _CheckInStrip({super.key, required this.onOpen, required this.onCheckedIn});

  final VoidCallback onOpen;
  final Future<void> Function() onCheckedIn;

  @override
  State<_CheckInStrip> createState() => _CheckInStripState();
}

class _CheckInStripState extends State<_CheckInStrip> {
  RewardsSummary? _r;
  bool _loading = false;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_r != null || _loading) return;
    _loading = true;
    AppScope.of(context).api.rewards().then((r) {
      if (mounted) setState(() => _r = r);
    }, onError: (_) {});
  }

  Future<void> _checkIn() async {
    setState(() => _busy = true);
    try {
      final (r, prize) = await AppScope.of(context).api.checkIn();
      if (!mounted) return;
      setState(() => _r = r);
      showMessage(
        context,
        prize.voucher > 0
            ? 'Day 7! You got a ${formatNaira(prize.voucher).replaceAll('.00', '')} voucher'
            : 'You got ${formatNaira(prize.cash).replaceAll('.00', '')} for checking in',
      );
      await widget.onCheckedIn();
    } on ApiException catch (e) {
      if (mounted) showMessage(context, e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final r = _r;
    if (r == null) return const SizedBox(height: 56);
    final next = r.nextPrize;
    final what = next.voucher > 0
        ? '${formatNaira(next.voucher).replaceAll('.00', '')} voucher'
        : formatNaira(next.cash).replaceAll('.00', '');
    final vouchers = r.vouchers.isEmpty ? '' : ' · ${r.vouchers.length} voucher${r.vouchers.length == 1 ? '' : 's'}';
    return Card(
      margin: EdgeInsets.zero,
      child: InkWell(
        key: const Key('home-rewards'),
        borderRadius: BorderRadius.circular(20),
        onTap: widget.onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: Brand.orange, borderRadius: BorderRadius.circular(12)),
                child: const Icon(Icons.local_fire_department_rounded, color: Brand.navy),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      r.checkedInToday ? '${r.streak}-day streak' : 'Check in today for $what',
                      style: theme.textTheme.titleSmall,
                    ),
                    Text(
                      r.checkedInToday ? 'Tomorrow: $what$vouchers' : 'Day ${r.streak + 1} of 7$vouchers',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (!r.checkedInToday)
                FilledButton(
                  key: const Key('home-checkin'),
                  style: compact,
                  onPressed: _busy ? null : _checkIn,
                  child: const Text('Check in'),
                )
              else
                const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ),
    );
  }
}

class _BalanceCard extends StatelessWidget {
  const _BalanceCard({
    required this.wallet,
    required this.hidden,
    required this.onToggle,
    required this.onAdd,
    required this.onSend,
  });

  final Wallet wallet;
  final bool hidden;
  final VoidCallback onToggle;
  final VoidCallback onAdd;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final white70 = Colors.white.withValues(alpha: 0.75);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: Brand.cardGradient,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [BoxShadow(color: Brand.blue.withValues(alpha: 0.3), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      child: CustomPaint(
        painter: _Rings(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
          child: _balanceBody(context, theme, white70),
        ),
      ),
    );
  }

  Widget _balanceBody(BuildContext context, ThemeData theme, Color white70) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.shield_outlined, size: 16, color: white70),
            const SizedBox(width: 6),
            Text('Available balance', style: theme.textTheme.bodyMedium?.copyWith(color: white70)),
            const SizedBox(width: 4),
            InkWell(
              onTap: onToggle,
              customBorder: const CircleBorder(),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                  size: 18,
                  color: white70,
                  semanticLabel: hidden ? 'Show balance' : 'Hide balance',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            hidden ? '₦ • • • • •' : formatNaira(wallet.balance),
            key: const Key('balance'),
            style: theme.textTheme.displaySmall?.copyWith(color: Colors.white),
          ),
        ),
        const SizedBox(height: 14),
        InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () async {
            await Clipboard.setData(ClipboardData(text: wallet.accountNumber));
            if (context.mounted) showMessage(context, 'Account number copied');
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'TAJBank · ${wallet.accountNumber}',
                  style: theme.textTheme.labelMedium?.copyWith(color: Colors.white),
                ),
                const SizedBox(width: 8),
                const Icon(Icons.copy_rounded, size: 14, color: Colors.white),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            Expanded(
              child: _CardButton(icon: Icons.add_rounded, label: 'Add money', onTap: onAdd, filled: false),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _CardButton(
                key: const Key('send'),
                icon: Icons.north_east_rounded,
                label: 'Send',
                onTap: onSend,
                filled: true,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _CardButton extends StatelessWidget {
  const _CardButton({super.key, required this.icon, required this.label, required this.onTap, required this.filled});

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final fg = filled ? Brand.navy : Colors.white;
    return Material(
      color: filled ? Brand.orange : Colors.white.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: SizedBox(
          height: 46,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: fg),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(color: fg),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Action {
  const _Action(this.label, this.icon, this.onTap, {this.badge});

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final String? badge; // "6%": the cashback on offer
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.actions});

  final List<_Action> actions;

  static Color _color(_Action a) => Brand.service(switch (a.label) {
    'To Avora' => 'avora',
    'To bank' => 'bank',
    'More' => 'government',
    final l => l.toLowerCase(),
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
        child: GridView.count(
          crossAxisCount: 4,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 6,
          childAspectRatio: 0.95,
          children: [
            for (final a in actions)
              InkWell(
                key: Key('action-${a.label.toLowerCase()}'),
                borderRadius: BorderRadius.circular(16),
                onTap: a.onTap,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Badge(
                      isLabelVisible: a.badge != null,
                      label: Text(a.badge ?? '', key: Key('badge-${a.label.toLowerCase()}')),
                      backgroundColor: Brand.orange,
                      textColor: Brand.navy,
                      offset: const Offset(10, -6),
                      child: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: _color(a).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Icon(a.icon, color: _color(a)),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(a.label, style: theme.textTheme.labelMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ClaimTag extends StatelessWidget {
  const _ClaimTag({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: Brand.cream,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        key: const Key('claim-tag'),
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.alternate_email_rounded, color: Brand.navy, size: 30),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Claim your @tag', style: theme.textTheme.titleSmall?.copyWith(color: Brand.navy)),
                    Text(
                      'Get paid free and instantly by anyone on Avora, no account number needed.',
                      style: theme.textTheme.bodySmall?.copyWith(color: Brand.navy),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Brand.navy),
            ],
          ),
        ),
      ),
    );
  }
}

class _SendAgain extends StatelessWidget {
  const _SendAgain({required this.items, required this.onTap});

  final List<Recipient> items;
  final ValueChanged<Recipient> onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Send again', style: theme.textTheme.titleMedium),
          const SizedBox(height: 12),
          SizedBox(
            height: 92,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, i) {
                final r = items[i];
                return InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => onTap(r),
                  child: SizedBox(
                    width: 68,
                    child: Column(
                      children: [
                        InitialsAvatar(text: r.accountName, size: 52),
                        const SizedBox(height: 6),
                        Text(
                          r.accountName.split(' ').first,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium,
                        ),
                        Text(
                          bankName(r.bankCode),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _Promo {
  const _Promo(this.title, this.body, this.icon, this.colors, this.onTap);

  final String title;
  final String body;
  final IconData icon;
  final List<Color> colors;
  final VoidCallback? onTap;
}

/// What's new and what Avora does better, one swipe at a time.
class _Discover extends StatefulWidget {
  const _Discover({required this.cards});

  final List<_Promo> cards;

  @override
  State<_Discover> createState() => _DiscoverState();
}

class _DiscoverState extends State<_Discover> {
  final _page = PageController(viewportFraction: 0.92);
  int _at = 0;

  @override
  void dispose() {
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      key: const Key('discover'),
      children: [
        SizedBox(
          height: 128,
          child: PageView(
            controller: _page,
            padEnds: false,
            onPageChanged: (i) => setState(() => _at = i),
            children: [
              for (final c in widget.cards)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Material(
                    borderRadius: BorderRadius.circular(20),
                    clipBehavior: Clip.antiAlias,
                    child: Ink(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: c.colors,
                        ),
                      ),
                      child: InkWell(
                        onTap: c.onTap,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      c.title,
                                      maxLines: 2,
                                      style: theme.textTheme.titleSmall?.copyWith(color: Colors.white),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      c.body,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall?.copyWith(color: Colors.white70),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 12),
                              Icon(c.icon, size: 44, color: Colors.white.withValues(alpha: 0.9)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < widget.cards.length; i++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: i == _at ? 18 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: i == _at ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _CardSkeleton extends StatelessWidget {
  const _CardSkeleton();

  @override
  Widget build(BuildContext context) => Container(
    height: 210,
    decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
    child: const Center(child: CircularProgressIndicator(color: Colors.white)),
  );
}

class _LoadError extends StatelessWidget {
  const _LoadError({required this.onRetry});

  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          const Icon(Icons.cloud_off_rounded, size: 36),
          const SizedBox(height: 8),
          const Text("We couldn't load your account."),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
        ],
      ),
    ),
  );
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          children: [
            Icon(Icons.receipt_long_outlined, size: 36, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 8),
            Text('No activity yet', style: theme.textTheme.titleSmall),
            Text('Add money to get started.', style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

/// Soft rings in the balance card's corner, after the logo's orbit.
class _Rings extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width * 0.92, size.height * 0.05);
    for (final (r, a) in [(70.0, 0.10), (120.0, 0.07), (175.0, 0.05)]) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 18
          ..color = Colors.white.withValues(alpha: a),
      );
    }
    canvas.drawCircle(
      Offset(size.width * 0.05, size.height * 1.05),
      60,
      Paint()..color = Brand.orange.withValues(alpha: 0.18),
    );
  }

  @override
  bool shouldRepaint(_Rings old) => false;
}
