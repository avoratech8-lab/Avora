import 'package:flutter/material.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/theme.dart';
import 'invite_screen.dart';

/// What Avora has paid the customer, in cash: cashback, savings profit and
/// invite rewards.
class EarningsScreen extends StatelessWidget {
  const EarningsScreen({super.key});

  static const _sources = [
    (
      'cashback',
      'Cashback',
      Icons.percent_rounded,
      '2% back on airtime and 3% on data, paid straight to your balance.',
    ),
    ('profit', 'Savings profit', Icons.savings_outlined, 'Your share of what your savings pots earned.'),
    ('referrals', 'Invite rewards', Icons.card_giftcard_rounded, 'For each friend who joins and verifies.'),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('What Avora paid you')),
      body: SafeArea(
        child: FutureBuilder<Earnings>(
          future: AppScope.of(context).api.earnings(),
          builder: (context, snap) {
            if (snap.hasError) {
              return Center(
                child: Text(
                  snap.error is ApiException ? (snap.error! as ApiException).message : 'Something went wrong.',
                ),
              );
            }
            final e = snap.data;
            if (e == null) return const Center(child: CircularProgressIndicator());
            final white70 = theme.textTheme.bodyMedium?.copyWith(color: Colors.white70);
            return ListView(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
              children: [
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('This month', style: white70),
                      Text(
                        formatNaira(e.month),
                        key: const Key('earned-month'),
                        style: theme.textTheme.headlineMedium?.copyWith(color: Colors.white),
                      ),
                      const SizedBox(height: 12),
                      Text('Today: ${formatNaira(e.today)}', style: white70),
                      Text('Since you joined: ${formatNaira(e.allTime)}', style: white70),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Real money in your balance or savings, not points, coins or vouchers with conditions.',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                for (final (key, label, icon, how) in _sources)
                  Card(
                    child: ListTile(
                      leading: Icon(icon, color: theme.colorScheme.primary),
                      title: Text(label),
                      subtitle: Text('$how\n${formatNaira(e.monthBy[key] ?? 0)} this month'),
                      isThreeLine: true,
                      trailing: Text(formatNaira(e.bySource[key] ?? 0), style: theme.textTheme.titleSmall),
                    ),
                  ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const InviteScreen())),
                  icon: const Icon(Icons.card_giftcard_rounded),
                  label: const Text('Invite a friend to earn more'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
