import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';
import 'savings_screens.dart' show percent;

String _naira(int kobo) => formatNaira(kobo).replaceAll('.00', '');

/// Auto-save: each evening, wallet money above an amount you keep moves into
/// a goal pot, where it earns every day.
class AutoSaveCard extends StatefulWidget {
  const AutoSaveCard({super.key, required this.goals, required this.onChanged});

  final List<SavingsPot> goals;
  final Future<void> Function() onChanged;

  @override
  State<AutoSaveCard> createState() => _AutoSaveCardState();
}

class _AutoSaveCardState extends State<AutoSaveCard> {
  AutoSave? _a;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_a != null) return;
    AppScope.of(context).api.autoSave().then((a) {
      if (mounted) setState(() => _a = a);
    }, onError: (_) {});
  }

  Future<void> _edit() async {
    if (widget.goals.isEmpty) {
      showMessage(context, 'Start a goal pot first, then auto-save can fill it.');
      return;
    }
    final a = await showModalBottomSheet<AutoSave>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _AutoSaveSheet(goals: widget.goals, current: _a ?? const AutoSave()),
    );
    if (a == null || !mounted) return;
    setState(() => _a = a);
    await widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final a = _a;
    final pot = widget.goals.where((p) => p.id == a?.potId).firstOrNull;
    final on = a != null && a.on && pot != null;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        key: const Key('autosave'),
        leading: Icon(Icons.nights_stay_rounded, color: theme.colorScheme.primary, size: 30),
        title: Text(on ? 'Auto-save is on' : 'Auto-save spare money'),
        subtitle: Text(
          on
              ? 'Every evening, money above ${_naira(a.keep)} moves to ${pot.name}.'
              : 'Every evening, move what you don\'t need into savings so it earns overnight.',
        ),
        isThreeLine: true,
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: _edit,
      ),
    );
  }
}

class _AutoSaveSheet extends StatefulWidget {
  const _AutoSaveSheet({required this.goals, required this.current});

  final List<SavingsPot> goals;
  final AutoSave current;

  @override
  State<_AutoSaveSheet> createState() => _AutoSaveSheetState();
}

class _AutoSaveSheetState extends State<_AutoSaveSheet> {
  late String _pot = widget.goals.any((p) => p.id == widget.current.potId)
      ? widget.current.potId
      : widget.goals.first.id;
  late final _keep = TextEditingController(text: widget.current.on ? '${widget.current.keep ~/ 100}' : '5000');
  bool _busy = false;

  @override
  void dispose() {
    _keep.dispose();
    super.dispose();
  }

  Future<void> _save({required bool on}) async {
    final keep = on ? parseNaira(_keep.text) : 0;
    if (keep == null) return;
    setState(() => _busy = true);
    try {
      final a = await AppScope.of(context).api.setAutoSave(potId: on ? _pot : '', keep: keep);
      if (mounted) Navigator.pop(context, a);
    } on ApiException catch (e) {
      if (mounted) showMessage(context, e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Auto-save', style: theme.textTheme.titleLarge),
          const SizedBox(height: 4),
          Text(
            'Each evening we move what\'s above this amount into your pot. Take it back any time, free.',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          Text('Keep in my balance', style: theme.textTheme.labelMedium),
          const SizedBox(height: 8),
          TextField(
            key: const Key('autosave-keep'),
            controller: _keep,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(prefixText: '₦ '),
          ),
          const SizedBox(height: 16),
          Text('Save into', style: theme.textTheme.labelMedium),
          Wrap(
            spacing: 8,
            children: [
              for (final p in widget.goals)
                ChoiceChip(
                  key: Key('autosave-pot-${p.id}'),
                  label: Text(p.name),
                  selected: p.id == _pot,
                  onSelected: (_) => setState(() => _pot = p.id),
                ),
            ],
          ),
          const SizedBox(height: 20),
          PrimaryButton(
            key: const Key('autosave-save'),
            label: widget.current.on ? 'Save changes' : 'Turn on auto-save',
            onPressed: _busy ? null : () => _save(on: true),
          ),
          if (widget.current.on)
            Center(
              child: TextButton(
                key: const Key('autosave-off'),
                onPressed: _busy ? null : () => _save(on: false),
                child: const Text('Turn off'),
              ),
            ),
        ],
      ),
    );
  }
}

/// "See how it grows": what a starting amount and a monthly top-up could
/// become in a goal pot (profit every day) or a locked plan.
class GrowthScreen extends StatefulWidget {
  const GrowthScreen({super.key, required this.rates});

  final SavingsRates rates;

  @override
  State<GrowthScreen> createState() => _GrowthScreenState();
}

/// What [start] plus [monthly] every 30 days grows to over [months] at
/// [bps] a year, with profit added every day.
int growDaily(int start, int monthly, int months, int bps) {
  var b = start;
  for (var d = 1; d <= months * 30; d++) {
    b += b * bps ~/ 10000 ~/ 365;
    if (d % 30 == 0 && d < months * 30) b += monthly;
  }
  return b;
}

class _GrowthScreenState extends State<GrowthScreen> {
  final _start = TextEditingController(text: '50000');
  final _monthly = TextEditingController(text: '20000');
  double _months = 12;

  @override
  void dispose() {
    _start.dispose();
    _monthly.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final start = parseNaira(_start.text) ?? 0;
    final monthly = parseNaira(_monthly.text) ?? 0;
    final months = _months.round();
    final put = start + monthly * (months - 1);
    final goal = growDaily(start, monthly, months, widget.rates.goalBps);
    final term = widget.rates.terms
        .where((t) => t.days <= months * 30)
        .fold<SavingsTerm?>(null, (best, t) => best == null || t.rateBps > best.rateBps ? t : best);
    // The starting amount locked, and the monthly top-ups in a goal pot.
    final locked = term == null
        ? null
        : start + start * term.rateBps ~/ 10000 * months ~/ 12 + growDaily(0, monthly, months, widget.rates.goalBps);
    Widget row(String label, String sub, int amount, Key key) => Card(
      child: ListTile(
        title: Text(label),
        subtitle: Text(sub),
        trailing: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(formatNaira(amount), key: key, style: theme.textTheme.titleMedium),
            if (amount > put)
              Text(
                '+${formatNaira(amount - put)}',
                style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary),
              ),
          ],
        ),
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('See how it grows')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('grow-start'),
                    controller: _start,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(labelText: 'Start with', prefixText: '₦ '),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const Key('grow-monthly'),
                    controller: _monthly,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(labelText: 'Add each month', prefixText: '₦ '),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text('For $months months', style: theme.textTheme.titleSmall),
            Slider(
              key: const Key('grow-months'),
              value: _months,
              min: 1,
              max: 24,
              divisions: 23,
              label: '$months',
              onChanged: (v) => setState(() => _months = v),
            ),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('In a goal pot after $months months', style: const TextStyle(color: Colors.white70)),
                  Text(
                    formatNaira(goal),
                    key: const Key('grow-goal'),
                    style: theme.textTheme.headlineMedium?.copyWith(color: Colors.white),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'You put in ${formatNaira(put)} · profit ${formatNaira(goal - put)}',
                    style: theme.textTheme.bodyMedium?.copyWith(color: Brand.peach),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            row(
              'Goal pot',
              'About ${percent(widget.rates.goalBps)} a year, added every day. Take it out any time.',
              goal,
              const Key('grow-row-goal'),
            ),
            if (term != null && locked != null)
              row(
                'Locked for ${term.days} days',
                'Your starting amount locked at about ${percent(term.rateBps)} a year; top-ups in a goal pot.',
                locked,
                const Key('grow-row-locked'),
              ),
            row('Left in your balance', 'No profit.', put, const Key('grow-row-balance')),
            const SizedBox(height: 12),
            Text(
              'A guide using expected rates, not a promise. Profit is a share of what our partner bank actually '
              'earns, so it can be higher or lower.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
