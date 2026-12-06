import 'package:flutter/material.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../dates.dart';
import '../money.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';
import 'security_screens.dart';

String _short(int kobo) => formatNaira(kobo).replaceAll('.00', '');

/// Savings circles (ajo, esusu): the ones I'm in and the invitations
/// waiting on me.
class CirclesScreen extends StatefulWidget {
  const CirclesScreen({super.key});

  @override
  State<CirclesScreen> createState() => _CirclesScreenState();
}

class _CirclesScreenState extends State<CirclesScreen> {
  List<SavingsCircle>? _circles;
  Object? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_circles == null && _error == null) _load();
  }

  Future<void> _load() async {
    try {
      final list = await AppScope.of(context).api.circles();
      if (mounted) {
        setState(() {
          _circles = list;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _go(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final list = _circles;
    final waiting = list?.where((c) => c.invited || c.owing).toList() ?? const <SavingsCircle>[];
    final rest = list?.where((c) => !c.invited && !c.owing).toList() ?? const <SavingsCircle>[];
    Widget header(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
      child: Text(text, style: theme.textTheme.titleSmall),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Savings circles')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('circle-new'),
        onPressed: () => _go(const NewCircleScreen()),
        icon: const Icon(Icons.group_add_rounded),
        label: const Text('Start a circle'),
      ),
      body: SafeArea(
        child: list == null
            ? Center(
                child: _error == null
                    ? const CircularProgressIndicator()
                    : OutlinedButton(
                        onPressed: () {
                          setState(() => _error = null);
                          _load();
                        },
                        child: const Text('Try again'),
                      ),
              )
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 96),
                  children: [
                    if (list.isEmpty) const _CirclesIntro(),
                    if (waiting.isNotEmpty) header('Waiting on you'),
                    for (final c in waiting)
                      _CircleTile(
                        circle: c,
                        onTap: () => _go(CircleScreen(circleId: c.id)),
                      ),
                    if (rest.isNotEmpty) header('Your circles'),
                    for (final c in rest)
                      _CircleTile(
                        circle: c,
                        onTap: () => _go(CircleScreen(circleId: c.id)),
                      ),
                  ],
                ),
              ),
      ),
    );
  }
}

class _CirclesIntro extends StatelessWidget {
  const _CirclesIntro();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    Widget point(IconData icon, String text) => Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: muted)),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        children: [
          Icon(Icons.diversity_3_rounded, size: 52, color: theme.colorScheme.primary),
          const SizedBox(height: 12),
          Text('Ajo, without the worry', style: theme.textTheme.titleMedium),
          const SizedBox(height: 16),
          point(
            Icons.groups_rounded,
            'Save with 1 to 11 friends on Avora. Everyone puts in the same amount each week '
            'or month, and each round one of you takes the whole pot.',
          ),
          point(
            Icons.lock_outline_rounded,
            'The money waits safely in Avora, not with an organiser. The pot pays out '
            'automatically the moment everyone has paid.',
          ),
          point(
            Icons.visibility_outlined,
            'Everyone sees who has paid and whose turn is next. Turn on autopay and '
            'never miss a round.',
          ),
          point(Icons.money_off_rounded, 'Free. No fees and no cut.'),
        ],
      ),
    );
  }
}

class _CircleTile extends StatelessWidget {
  const _CircleTile({required this.circle, required this.onTap});

  final SavingsCircle circle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = circle;
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final String line = switch (c.status) {
      CircleStatus.forming when c.invited => '${c.creator} invited you',
      CircleStatus.forming => '${c.joined.length} of ${c.members.length} joined · not started',
      CircleStatus.active => 'Round ${c.round} of ${c.rounds} · ${c.payoutTo} takes ${_short(c.pot)}',
      CircleStatus.done => 'Complete · ${c.rounds} rounds',
      CircleStatus.cancelled => 'Cancelled',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          key: Key('circle-${c.name}'),
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 20,
                      backgroundColor: Brand.blue.withValues(alpha: 0.12),
                      child: const Icon(Icons.diversity_3_rounded, color: Brand.blue, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(c.name, style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis),
                          Text(line, style: muted, maxLines: 1, overflow: TextOverflow.ellipsis),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(_short(c.amount), style: theme.textTheme.titleSmall),
                        Text('a ${c.frequency.unit}', style: muted),
                      ],
                    ),
                  ],
                ),
                if (c.status == CircleStatus.active) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: c.pot == 0 ? 0 : c.collected / c.pot,
                      minHeight: 6,
                      color: c.owing ? Brand.warning : Brand.blue,
                      backgroundColor: theme.colorScheme.surfaceContainerHighest,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One circle: the pot, whose turn it is, who has paid, and what I can do.
class CircleScreen extends StatefulWidget {
  const CircleScreen({super.key, required this.circleId});

  final String circleId;

  @override
  State<CircleScreen> createState() => _CircleScreenState();
}

class _CircleScreenState extends State<CircleScreen> {
  SavingsCircle? _circle;
  Object? _error;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_circle == null && _error == null) _load();
  }

  Future<void> _load() async {
    try {
      final c = await AppScope.of(context).api.circle(widget.circleId);
      if (mounted) setState(() => _circle = c);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<String?> _pin(String subtitle) => showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => PinCheckSheet(title: 'Enter your PIN', subtitle: subtitle),
  );

  Future<void> _act(Future<SavingsCircle> Function(AvoraApi api) f, String done) async {
    setState(() => _busy = true);
    try {
      final c = await f(AppScope.of(context).api);
      if (!mounted) return;
      setState(() => _circle = c);
      showMessage(context, done);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _join() async {
    final c = _circle!;
    final autopay = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Join ${c.name}', style: Theme.of(sheet).textTheme.titleLarge),
              const SizedBox(height: 6),
              Text(
                'Turn on autopay and your ${_short(c.amount)} goes in on each due date, so the round can pay out on '
                'time. You can turn it off whenever you like.',
              ),
              const SizedBox(height: 16),
              PrimaryButton(
                key: const Key('circle-join-autopay'),
                label: 'Join with autopay',
                onPressed: () => Navigator.pop(sheet, true),
              ),
              TextButton(
                key: const Key('circle-join-manual'),
                onPressed: () => Navigator.pop(sheet, false),
                child: const Text("Join, I'll pay each round myself"),
              ),
            ],
          ),
        ),
      ),
    );
    if (autopay == null || !mounted) return;
    final pin = await _pin('to join ${c.name}');
    if (pin == null || !mounted) return;
    await _act((api) => api.joinCircle(c.id, pin: pin, autopay: autopay), "You're in. We'll tell you when it starts.");
  }

  Future<void> _pay() async {
    final c = _circle!;
    final pin = await _pin('to put ${_short(c.amount)} into ${c.name}');
    if (pin == null || !mounted) return;
    await _act((api) => api.payCircle(c.id, pin), 'Paid ${_short(c.amount)} for round ${c.round}');
  }

  Future<void> _autopay(bool on) async {
    final c = _circle!;
    var pin = '';
    if (on) {
      final p = await _pin('to pay ${c.name} automatically');
      if (p == null || !mounted) return;
      pin = p;
    }
    await _act((api) => api.setCircleAutopay(c.id, on: on, pin: pin), on ? 'Autopay is on' : 'Autopay is off');
  }

  Future<void> _cancel() async {
    final c = _circle!;
    setState(() => _busy = true);
    try {
      await AppScope.of(context).api.cancelCircle(c.id);
      if (!mounted) return;
      showMessage(context, 'Circle cancelled. No money moved.');
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        showError(context, e);
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = _circle;
    if (c == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(
          child: _error == null
              ? const CircularProgressIndicator()
              : Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    _error is ApiException ? (_error as ApiException).message : 'Something went wrong.',
                    textAlign: TextAlign.center,
                  ),
                ),
        ),
      );
    }
    final me = c.me;
    final white70 = theme.textTheme.bodyMedium?.copyWith(color: Colors.white70);
    final String headline = switch (c.status) {
      CircleStatus.forming => '${_short(c.amount)} ${c.frequency.label.toLowerCase()}',
      CircleStatus.active => '${_short(c.collected)} of ${_short(c.pot)} in',
      CircleStatus.done => '${_short(c.paidOut)} paid out',
      CircleStatus.cancelled => 'Cancelled',
    };
    final String sub = switch (c.status) {
      CircleStatus.forming when c.invited => '${c.creator} invited you. You\'d take the pot in round ${me!.position}.',
      CircleStatus.forming =>
        '${c.joined.length} of ${c.members.length} have joined. Each payout will be '
            '${_short(c.amount * c.joined.length)}.',
      CircleStatus.active => 'Round ${c.round} of ${c.rounds}: ${c.payoutTo} takes it. Due ${formatDate(c.dueAt!)}.',
      CircleStatus.done => 'Every member has had their turn.',
      CircleStatus.cancelled => 'It never started, so no money moved.',
    };
    return Scaffold(
      appBar: AppBar(title: Text(c.name)),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                  children: [
                    Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Savings circle', style: white70),
                          const SizedBox(height: 6),
                          Text(
                            headline,
                            key: const Key('circle-headline'),
                            style: theme.textTheme.headlineSmall?.copyWith(color: Colors.white),
                          ),
                          if (c.status == CircleStatus.active) ...[
                            const SizedBox(height: 10),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: c.pot == 0 ? 0 : c.collected / c.pot,
                                minHeight: 8,
                                color: Brand.orange,
                                backgroundColor: Colors.white24,
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Text(sub, key: const Key('circle-sub'), style: white70),
                          if (c.myTurn > 0 && c.status == CircleStatus.active) ...[
                            const SizedBox(height: 8),
                            Text(
                              me!.received
                                  ? 'You had your turn in round ${c.myTurn}.'
                                  : (c.myTurn == c.round
                                        ? "It's your turn. The pot comes to you when everyone has paid."
                                        : 'Your turn: round ${c.myTurn}, ${_short(c.pot)}.'),
                              style: theme.textTheme.bodySmall?.copyWith(color: Brand.peach),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (me != null &&
                        c.myTurn > 0 &&
                        (c.status == CircleStatus.active || c.status == CircleStatus.forming))
                      SwitchListTile(
                        key: const Key('circle-autopay'),
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Autopay'),
                        subtitle: Text('Pay ${_short(c.amount)} automatically on each due date'),
                        value: me.autopay,
                        onChanged: _busy ? null : _autopay,
                      ),
                    const SizedBox(height: 12),
                    Text('Payout order', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    for (final m in c.members.where((m) => m.status != CircleMemberStatus.declined))
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: InitialsAvatar(text: m.label, size: 40),
                        title: Text(m.you ? 'You' : m.label),
                        subtitle: Text(_memberLine(c, m)),
                        trailing: _MemberMark(circle: c, member: m),
                      ),
                    const SizedBox(height: 8),
                    Text(
                      'Contributions wait in this circle\'s own account at Avora, not with any member, and the pot is '
                      'paid out automatically once everyone has paid for the round. No fees.',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ),
            Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 16), child: _actions(c)),
          ],
        ),
      ),
    );
  }

  String _memberLine(SavingsCircle c, CircleMember m) {
    if (m.status == CircleMemberStatus.invited) return 'Invited · round ${m.position}';
    if (m.received) return 'Round ${m.position} · took the pot';
    if (c.status == CircleStatus.active && m.position == c.round) return 'Round ${m.position} · this round';
    return 'Round ${m.position}${m.autopay ? ' · autopay' : ''}';
  }

  Widget _actions(SavingsCircle c) {
    if (c.invited) {
      return Row(
        children: [
          Expanded(
            child: OutlinedButton(
              key: const Key('circle-decline'),
              onPressed: _busy ? null : () => _act((api) => api.declineCircle(c.id), 'Declined'),
              child: const Text('Decline'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 2,
            child: PrimaryButton(key: const Key('circle-join'), label: 'Join', loading: _busy, onPressed: _join),
          ),
        ],
      );
    }
    if (c.status == CircleStatus.forming && c.mine) {
      return Row(
        children: [
          Expanded(
            child: OutlinedButton(
              key: const Key('circle-cancel'),
              onPressed: _busy ? null : _cancel,
              child: const Text('Cancel'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 2,
            child: PrimaryButton(
              key: const Key('circle-start'),
              label: 'Start with ${c.joined.length}',
              loading: _busy,
              onPressed: c.joined.length < 2
                  ? null
                  : () => _act((api) => api.startCircle(c.id), '${c.name} has started'),
            ),
          ),
        ],
      );
    }
    if (c.owing) {
      return PrimaryButton(
        key: const Key('circle-pay'),
        label: 'Pay ${_short(c.amount)} for round ${c.round}',
        loading: _busy,
        onPressed: _pay,
      );
    }
    return const SizedBox.shrink();
  }
}

class _MemberMark extends StatelessWidget {
  const _MemberMark({required this.circle, required this.member});

  final SavingsCircle circle;
  final CircleMember member;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, Color color) = switch ((circle.status, member)) {
      (_, CircleMember(status: CircleMemberStatus.invited)) => (Icons.mail_outline_rounded, Brand.warning),
      (CircleStatus.active, CircleMember(paid: true)) => (Icons.check_circle_rounded, Brand.blue),
      (CircleStatus.active, _) => (Icons.schedule_rounded, Brand.warning),
      (_, CircleMember(received: true)) => (Icons.check_circle_rounded, Brand.blue),
      _ => (Icons.person_rounded, Colors.grey),
    };
    return Icon(icon, size: 20, color: color);
  }
}

/// Starts a savings circle: the amount, how often, and who's in, in payout
/// order.
class NewCircleScreen extends StatefulWidget {
  const NewCircleScreen({super.key});

  @override
  State<NewCircleScreen> createState() => _NewCircleScreenState();
}

class _NewCircleScreenState extends State<NewCircleScreen> {
  final _name = TextEditingController();
  final _amount = TextEditingController();
  final _who = TextEditingController();
  final _people = <(Person, String)>[]; // and what to send: @tag or the number as typed
  var _frequency = CircleFrequency.monthly;
  bool _finding = false;
  bool _busy = false;

  @override
  void dispose() {
    for (final c in [_name, _amount, _who]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _add() async {
    final q = _who.text.trim();
    if (q.isEmpty) return;
    setState(() => _finding = true);
    try {
      final p = await AppScope.of(context).api.findPerson(q);
      if (!mounted) return;
      final to = p.tag.isNotEmpty ? '@${p.tag}' : q;
      if (_people.any((x) => x.$2 == to)) {
        showMessage(context, '${p.name} is already in.');
      } else if (_people.length >= 11) {
        showMessage(context, 'A circle can have up to 12 people, you included.');
      } else {
        setState(() => _people.add((p, to)));
        _who.clear();
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _finding = false);
    }
  }

  Future<void> _create() async {
    final amount = parseNaira(_amount.text);
    if (amount == null) return;
    setState(() => _busy = true);
    try {
      final c = await AppScope.of(context).api.createCircle(
        name: _name.text.trim(),
        amount: amount,
        frequency: _frequency,
        people: [for (final p in _people) p.$2],
      );
      if (!mounted) return;
      showMessage(context, 'Invited ${_people.length} ${_people.length == 1 ? 'person' : 'people'}');
      Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => CircleScreen(circleId: c.id)));
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final amount = parseNaira(_amount.text);
    final size = _people.length + 1;
    final ready = _name.text.trim().isNotEmpty && amount != null && amount > 0 && _people.isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('Start a circle')),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                children: [
                  TextField(
                    key: const Key('circle-name'),
                    controller: _name,
                    maxLength: 40,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(labelText: 'Name', hintText: 'e.g. Office ajo'),
                    onChanged: (_) => setState(() {}),
                  ),
                  TextField(
                    key: const Key('circle-amount'),
                    controller: _amount,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: theme.textTheme.titleLarge,
                    decoration: const InputDecoration(
                      labelText: 'Each person puts in',
                      prefixText: '₦ ',
                      hintText: '0',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 12),
                  SegmentedButton<CircleFrequency>(
                    segments: [for (final f in CircleFrequency.values) ButtonSegment(value: f, label: Text(f.label))],
                    selected: {_frequency},
                    onSelectionChanged: (s) => setState(() => _frequency = s.first),
                  ),
                  const SizedBox(height: 20),
                  Text("Who's in, in payout order", style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  Text(
                    'You go first. Add people in the order they\'ll take the pot.',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('circle-person'),
                          controller: _who,
                          autocorrect: false,
                          decoration: const InputDecoration(hintText: '@tag or phone number'),
                          onSubmitted: (_) => _add(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filledTonal(
                        key: const Key('circle-add'),
                        tooltip: 'Add',
                        onPressed: _finding ? null : _add,
                        icon: _finding
                            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.person_add_alt_1_rounded),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(child: Text('1')),
                    title: Text('You'),
                  ),
                  for (var i = 0; i < _people.length; i++)
                    ListTile(
                      key: Key('circle-member-$i'),
                      contentPadding: EdgeInsets.zero,
                      leading: CircleAvatar(child: Text('${i + 2}')),
                      title: Text(_people[i].$1.name),
                      subtitle: Text(_people[i].$2),
                      trailing: IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => setState(() => _people.removeAt(i)),
                      ),
                    ),
                  if (amount != null && amount > 0 && _people.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Brand.orange.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(
                        '$size people × ${_short(amount)} = a ${_short(amount * size)} pot every '
                        '${_frequency.unit}, for $size ${_frequency.unit}s. Everyone gets an invitation to join.',
                        key: const Key('circle-summary'),
                        style: theme.textTheme.bodyMedium?.copyWith(color: Brand.navy),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: PrimaryButton(
                key: const Key('circle-create'),
                label: _people.isEmpty ? 'Invite people' : 'Invite ${_people.length}',
                loading: _busy,
                onPressed: ready ? _create : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
