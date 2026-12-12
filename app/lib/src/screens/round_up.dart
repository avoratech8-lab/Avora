import 'package:flutter/material.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';

String _short(int kobo) => formatNaira(kobo).replaceAll('.00', '');

/// The Savings tab's round-up switch: save the change from every payment.
class RoundUpCard extends StatefulWidget {
  const RoundUpCard({super.key, required this.goals, required this.onChanged});

  final List<SavingsPot> goals; // open goal pots
  final VoidCallback onChanged;

  @override
  State<RoundUpCard> createState() => _RoundUpCardState();
}

class _RoundUpCardState extends State<RoundUpCard> {
  RoundUp? _r;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_r == null) _load();
  }

  Future<void> _load() async {
    try {
      final r = await AppScope.of(context).api.roundUp();
      if (mounted) setState(() => _r = r);
    } catch (_) {
      // The card just stays hidden.
    }
  }

  Future<void> _edit() async {
    final r = _r;
    if (r == null) return;
    final saved = await showModalBottomSheet<RoundUp>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _RoundUpSheet(current: r, goals: widget.goals),
    );
    if (saved == null || !mounted) return;
    setState(() => _r = saved);
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final r = _r;
    if (r == null) return const SizedBox.shrink();
    final pot = widget.goals.where((p) => p.id == r.potId).firstOrNull;
    final on = r.on && pot != null;
    return Material(
      color: on ? Brand.cream : theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        key: const Key('roundup'),
        borderRadius: BorderRadius.circular(20),
        onTap: _edit,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(Icons.autorenew_rounded, color: on ? Brand.navy : theme.colorScheme.primary, size: 30),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(on ? 'Saving as you spend' : 'Save as you spend', style: theme.textTheme.titleSmall),
                    Text(
                      on
                          ? '${_describe(r)}, into ${pot.name}.'
                          : 'Round each payment up, or save a percentage of it, without thinking about it.',
                      key: const Key('roundup-status'),
                      style: theme.textTheme.bodySmall,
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

String _describe(RoundUp r) => [
  if (r.step > 0) 'Rounding up to the next ${_short(r.step)}',
  if (r.percent > 0) '${r.step > 0 ? 'plus' : 'Saving'} ${r.percent}% of every payment',
].join(' ');

class _RoundUpSheet extends StatefulWidget {
  const _RoundUpSheet({required this.current, required this.goals});

  final RoundUp current;
  final List<SavingsPot> goals;

  @override
  State<_RoundUpSheet> createState() => _RoundUpSheetState();
}

class _RoundUpSheetState extends State<_RoundUpSheet> {
  late String _pot = widget.goals.any((p) => p.id == widget.current.potId)
      ? widget.current.potId
      : (widget.goals.firstOrNull?.id ?? '');
  late int _step = widget.current.on ? widget.current.step : 10000;
  late int _percent = widget.current.percent;
  bool _busy = false;
  String? _error;

  Future<void> _save(String potId) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final r = await AppScope.of(context).api.setRoundUp(potId: potId, step: _step, percent: _percent);
      if (mounted) Navigator.pop(context, r);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e is ApiException ? e.message : 'Something went wrong. Try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final example = 245000; // ₦2,450
    final extra = RoundUp(potId: 'x', step: _step, percent: _percent).extraFor(example);
    final nothing = _step == 0 && _percent == 0;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Save as you spend', style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(
              nothing
                  ? 'Choose a round-up, a percentage, or both.'
                  : 'Pay ${_short(example)} and we save ${formatNaira(extra)} too. It works on transfers, bills, '
                        'Avora payments and card payments, and skips when your balance is too low.',
              key: const Key('roundup-example'),
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            if (widget.goals.isEmpty)
              Text(
                'Open a goal pot first. What you save goes into it.',
                style: theme.textTheme.bodyMedium?.copyWith(color: Brand.warning),
              )
            else ...[
              Text('Round up to the next', style: theme.textTheme.labelMedium),
              const SizedBox(height: 8),
              SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('Off')),
                  ButtonSegment(value: 1000, label: Text('₦10')),
                  ButtonSegment(value: 10000, label: Text('₦100')),
                  ButtonSegment(value: 100000, label: Text('₦1,000')),
                ],
                selected: {_step},
                onSelectionChanged: (s) => setState(() => _step = s.first),
              ),
              const SizedBox(height: 16),
              Text('And save a percentage of each payment', style: theme.textTheme.labelMedium),
              const SizedBox(height: 8),
              SegmentedButton<int>(
                key: const Key('spend-save-percent'),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('Off')),
                  ButtonSegment(value: 1, label: Text('1%')),
                  ButtonSegment(value: 2, label: Text('2%')),
                  ButtonSegment(value: 5, label: Text('5%')),
                  ButtonSegment(value: 10, label: Text('10%')),
                ],
                selected: {_percent},
                onSelectionChanged: (s) => setState(() => _percent = s.first),
              ),
              const SizedBox(height: 16),
              Text('Save into', style: theme.textTheme.labelMedium),
              RadioGroup<String>(
                groupValue: _pot,
                onChanged: (v) => setState(() => _pot = v ?? _pot),
                child: Column(
                  children: [
                    for (final p in widget.goals)
                      RadioListTile<String>(
                        key: Key('roundup-pot-${p.name}'),
                        contentPadding: EdgeInsets.zero,
                        value: p.id,
                        title: Text(p.name),
                        subtitle: Text(formatNaira(p.balance)),
                      ),
                  ],
                ),
              ),
            ],
            if (_error != null) Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            const SizedBox(height: 12),
            PrimaryButton(
              key: const Key('roundup-save'),
              label: widget.current.on ? 'Save' : 'Turn on',
              loading: _busy,
              onPressed: _pot.isEmpty || nothing ? null : () => _save(_pot),
            ),
            if (widget.current.on)
              TextButton(
                key: const Key('roundup-off'),
                onPressed: _busy ? null : () => _save(''),
                child: const Text('Turn off'),
              ),
          ],
        ),
      ),
    );
  }
}
