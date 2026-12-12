import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';

/// Me → Limits: the account's KYC tier, what it allows, and BVN or NIN
/// verification to move up.
class LimitsScreen extends StatefulWidget {
  const LimitsScreen({super.key});

  @override
  State<LimitsScreen> createState() => _LimitsScreenState();
}

class _LimitsScreenState extends State<LimitsScreen> {
  KycStatus? _status;
  Object? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_status == null && _error == null) {
      AppScope.of(context).api.kycStatus().then(
        (s) {
          if (mounted) setState(() => _status = s);
        },
        onError: (Object e) {
          if (mounted) setState(() => _error = e);
        },
      );
    }
  }

  Future<void> _verify(String kind) async {
    final s = await showModalBottomSheet<KycStatus>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _VerifySheet(kind: kind, needsCode: kind == 'bvn' && (_status?.bvnNeedsCode ?? false)),
    );
    if (s == null || !mounted) return;
    final raised = s.tier > (_status?.tier ?? 1);
    setState(() => _status = s);
    showMessage(context, raised ? "You're now on Tier ${s.tier}" : '${kind.toUpperCase()} verified');
  }

  Future<void> _address() async {
    final s = await showModalBottomSheet<KycStatus>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => const _AddressSheet(),
    );
    if (s == null || !mounted) return;
    setState(() => _status = s);
    showMessage(context, "Thanks. We'll check your address and let you know.");
  }

  @override
  Widget build(BuildContext context) {
    final s = _status;
    return Scaffold(
      appBar: AppBar(title: const Text('Limits')),
      body: s == null
          ? Center(
              child: _error == null ? const CircularProgressIndicator() : const Text("We couldn't load your limits."),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              children: [
                _TierCard(status: s),
                const SizedBox(height: 20),
                if (s.inReview) ...[const _ReviewBanner(), const SizedBox(height: 20)],
                if (s.tier < 3 && !s.inReview) ...[
                  Text('Raise your limits', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 10),
                  Card(
                    child: Column(
                      children: [
                        _IdTile(
                          kind: 'bvn',
                          label: 'Bank Verification Number',
                          hint: 'Dial *565*0# on the phone line linked to your bank to get it.',
                          verified: s.bvnVerified,
                          onTap: () => _verify('bvn'),
                        ),
                        const Divider(indent: 56),
                        _IdTile(
                          kind: 'nin',
                          label: 'National Identification Number',
                          hint: 'Dial *346# from the phone line linked to your NIN.',
                          verified: s.ninVerified,
                          onTap: () => _verify('nin'),
                        ),
                        if (s.usesAddress) ...[const Divider(indent: 56), _AddressTile(status: s, onTap: _address)],
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
                Text('All tiers', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 10),
                for (final t in s.tiers) _TierRow(tier: t, current: t.tier == s.tier),
                const SizedBox(height: 12),
                Text(
                  'Limits are set by the Central Bank of Nigeria for each KYC tier. Transfers and bill payments '
                  'count towards the daily limit, which resets at midnight. Money sent to you that would take '
                  'you past your maximum balance goes back to the sender.',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ),
    );
  }
}

class _TierCard extends StatelessWidget {
  const _TierCard({required this.status});

  final KycStatus status;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = status.limits;
    final white = theme.textTheme.bodyMedium?.copyWith(color: Colors.white.withValues(alpha: 0.8));
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(gradient: Brand.cardGradient, borderRadius: BorderRadius.circular(24)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.workspace_premium_rounded, color: Brand.orange),
              const SizedBox(width: 8),
              Text(
                'Tier ${status.tier}',
                key: const Key('tier'),
                style: theme.textTheme.titleLarge?.copyWith(color: Colors.white),
              ),
            ],
          ),
          if (status.legalName.isNotEmpty && !status.inReview) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                const Icon(Icons.verified_rounded, color: Colors.white, size: 16),
                const SizedBox(width: 6),
                Text(status.legalName, key: const Key('legal-name'), style: white),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Send per day', style: white),
                    const SizedBox(height: 2),
                    Text(formatNaira(l.dailySend), style: theme.textTheme.titleMedium?.copyWith(color: Colors.white)),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Maximum balance', style: white),
                    const SizedBox(height: 2),
                    Text(
                      l.maxBalance == 0 ? 'No limit' : formatNaira(l.maxBalance),
                      style: theme.textTheme.titleMedium?.copyWith(color: Colors.white),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _IdTile extends StatelessWidget {
  const _IdTile({
    required this.kind,
    required this.label,
    required this.hint,
    required this.verified,
    required this.onTap,
  });

  final String kind;
  final String label;
  final String hint;
  final bool verified;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      key: Key('verify-$kind'),
      leading: Icon(
        verified ? Icons.verified_rounded : Icons.badge_outlined,
        color: verified ? Brand.blue : theme.colorScheme.primary,
      ),
      title: Text(kind.toUpperCase(), style: theme.textTheme.titleSmall),
      subtitle: Text(verified ? 'Verified' : label),
      trailing: verified ? null : const Chip(label: Text('Verify'), visualDensity: VisualDensity.compact),
      onTap: verified ? null : onTap,
    );
  }
}

class _TierRow extends StatelessWidget {
  const _TierRow({required this.tier, required this.current});

  final KycTier tier;
  final bool current;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: current ? Brand.blue : theme.colorScheme.outlineVariant, width: current ? 2 : 1),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 18,
            backgroundColor: current ? Brand.blue : theme.colorScheme.surfaceContainerHighest,
            child: Text(
              '${tier.tier}',
              style: theme.textTheme.titleSmall?.copyWith(color: current ? Colors.white : null),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(tier.needs, style: theme.textTheme.titleSmall),
                Text(
                  '${formatNaira(tier.dailySend)} a day · '
                  '${tier.maxBalance == 0 ? 'no balance limit' : 'hold up to ${formatNaira(tier.maxBalance)}'}',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          if (current) const Icon(Icons.check_circle_rounded, color: Brand.blue),
        ],
      ),
    );
  }
}

class _ReviewBanner extends StatelessWidget {
  const _ReviewBanner();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      key: const Key('kyc-review'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Brand.orange.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(16)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.hourglass_top_rounded, color: Brand.orange),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("We're checking your details", style: theme.textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(
                  'Our team needs to take a closer look before we raise your limits. '
                  "We'll let you know, usually within 2 working days. Your account works as normal meanwhile.",
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AddressTile extends StatelessWidget {
  const _AddressTile({required this.status, required this.onTap});

  final KycStatus status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final st = status.addressStatus;
    final canSend = (st == 'none' || st == 'rejected') && (status.bvnVerified || status.ninVerified);
    return ListTile(
      key: const Key('verify-address'),
      leading: Icon(
        st == 'verified' ? Icons.verified_rounded : Icons.home_outlined,
        color: st == 'verified' ? Brand.blue : theme.colorScheme.primary,
      ),
      title: Text('Home address', style: theme.textTheme.titleSmall),
      subtitle: Text(switch (st) {
        'verified' => 'Verified',
        'pending' => 'Checking: ${status.address}',
        'rejected' => "We couldn't confirm it. Send it again.",
        _ => status.bvnVerified || status.ninVerified ? 'Where you live now' : 'Verify your BVN or NIN first',
      }),
      trailing: canSend ? const Chip(label: Text('Add'), visualDensity: VisualDensity.compact) : null,
      onTap: canSend ? onTap : null,
    );
  }
}

/// Formats typed digits as DD/MM/YYYY.
class _DateFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final d = newValue.text.replaceAll(RegExp(r'\D'), '');
    final b = StringBuffer();
    for (var i = 0; i < d.length && i < 8; i++) {
      if (i == 2 || i == 4) b.write('/');
      b.write(d[i]);
    }
    final t = b.toString();
    return TextEditingValue(
      text: t,
      selection: TextSelection.collapsed(offset: t.length),
    );
  }
}

/// Turns DD/MM/YYYY into YYYY-MM-DD, or null if it isn't a real past date.
String? isoDate(String ddmmyyyy) {
  final m = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$').firstMatch(ddmmyyyy);
  if (m == null) return null;
  final day = int.parse(m[1]!), month = int.parse(m[2]!), year = int.parse(m[3]!);
  final d = DateTime(year, month, day);
  if (d.year != year || d.month != month || d.day != day || year < 1900 || d.isAfter(DateTime.now())) return null;
  return '${m[3]}-${m[2]}-${m[1]}';
}

/// Verifies a BVN or NIN. A BVN, when [needsCode] is set, takes two more
/// steps first, as NIBSS requires: pick where the approval code goes (a
/// phone or email the customer's bank holds), then type it.
class _VerifySheet extends StatefulWidget {
  const _VerifySheet({required this.kind, this.needsCode = false});

  final String kind;
  final bool needsCode;

  @override
  State<_VerifySheet> createState() => _VerifySheetState();
}

class _VerifySheetState extends State<_VerifySheet> {
  final _number = TextEditingController();
  final _dob = TextEditingController();
  final _code = TextEditingController();
  bool _consent = false;
  bool _busy = false;
  String? _error;

  /// The open approval, once started; [BvnConsent.sentTo] is set once the
  /// code has gone out.
  BvnConsent? _approval;
  String _mode = '';

  @override
  void dispose() {
    _number.dispose();
    _dob.dispose();
    _code.dispose();
    super.dispose();
  }

  bool get _detailsReady => _number.text.length == 11 && isoDate(_dob.text) != null && _consent && !_busy;

  Future<void> _run(Future<void> Function(AvoraApi api) step) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await step(AppScope.of(context).api);
      if (mounted) setState(() => _busy = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is ApiException ? e.message : 'Something went wrong. Please try again.';
        // An expired or used approval can't be retried: start over.
        if (e is ApiException && e.code == 'kyc_bad_code' && !e.message.startsWith('That code is wrong')) {
          _approval = null;
          _code.clear();
        }
      });
    }
  }

  Future<void> _verify() => _run((api) async {
    final s = await api.verifyKyc(
      kind: widget.kind,
      number: _number.text,
      dateOfBirth: isoDate(_dob.text)!,
      consent: _consent,
      consentId: _approval?.id,
      code: _code.text,
    );
    if (mounted) Navigator.of(context).pop(s);
  });

  Future<void> _start() => _run((api) async {
    final a = await api.startBvnConsent(number: _number.text, dateOfBirth: isoDate(_dob.text)!, consent: _consent);
    _approval = a;
    _mode = a.contacts.first.mode;
  });

  Future<void> _send() => _run((api) async {
    _approval = await api.sendBvnCode(_approval!.id, _mode);
    _code.clear();
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final a = _approval;
    final Widget step;
    if (a == null) {
      step = _details(theme);
    } else if (a.sentTo.isEmpty) {
      step = _pickContact(theme, a);
    } else {
      step = _enterCode(theme, a);
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(24, 0, 24, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(child: SingleChildScrollView(child: step)),
    );
  }

  Widget _details(ThemeData theme) {
    final name = widget.kind.toUpperCase();
    final body = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Verify your $name', style: theme.textTheme.titleLarge),
        const SizedBox(height: 6),
        Text(
          "We check it with ${widget.kind == 'bvn' ? 'NIBSS' : 'NIMC'} through our partner bank. "
          'The name on it becomes your account name. We only keep the last 4 digits.',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        TextField(
          key: const Key('id-number'),
          controller: _number,
          autofocus: true,
          keyboardType: TextInputType.number,
          maxLength: 11,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(labelText: '11-digit $name', counterText: ''),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('dob'),
          controller: _dob,
          keyboardType: TextInputType.number,
          inputFormatters: [_DateFormatter()],
          decoration: InputDecoration(
            labelText: 'Date of birth',
            hintText: 'DD/MM/YYYY',
            helperText: 'As it is on your $name record',
            errorText: _error,
            errorMaxLines: 3,
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 8),
        CheckboxListTile(
          key: const Key('kyc-consent'),
          value: _consent,
          onChanged: (v) => setState(() => _consent = v ?? false),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(
            'I agree that Avora may check this $name and screen it as the law requires, '
            'under the Nigeria Data Protection Act. Avora never shares it for marketing.',
            style: body,
          ),
        ),
        const SizedBox(height: 8),
        PrimaryButton(
          key: const Key('id-submit'),
          label: widget.needsCode ? 'Continue' : 'Verify',
          loading: _busy,
          onPressed: _detailsReady ? (widget.needsCode ? _start : _verify) : null,
        ),
      ],
    );
  }

  Widget _pickContact(ThemeData theme, BvnConsent a) {
    final muted = theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Approve the check', style: theme.textTheme.titleLarge),
        const SizedBox(height: 6),
        Text(
          'NIBSS will send a one-time code to the phone number or email your bank has for this BVN. '
          'Where should it go?',
          style: muted,
        ),
        const SizedBox(height: 12),
        RadioGroup<String>(
          groupValue: _mode,
          onChanged: (v) => setState(() => _mode = v ?? _mode),
          child: Column(
            children: [
              for (final c in a.contacts)
                RadioListTile<String>(
                  key: Key('bvn-contact-${c.mode}'),
                  value: c.mode,
                  contentPadding: EdgeInsets.zero,
                  title: Text(c.to),
                  subtitle: Text(c.mode == 'sms' ? 'Text message' : (c.mode == 'email' ? 'Email' : c.mode)),
                ),
            ],
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 4),
          Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
        ],
        const SizedBox(height: 4),
        Text(
          "Not yours any more? Ask your bank to update your BVN's phone number, or verify with your NIN instead.",
          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        PrimaryButton(key: const Key('bvn-send'), label: 'Send code', loading: _busy, onPressed: _busy ? null : _send),
      ],
    );
  }

  Widget _enterCode(ThemeData theme, BvnConsent a) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Enter the code', style: theme.textTheme.titleLarge),
        const SizedBox(height: 6),
        Text(
          'We sent it to ${a.sentTo}. It works for a few minutes.',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        TextField(
          key: const Key('bvn-code'),
          controller: _code,
          autofocus: true,
          keyboardType: TextInputType.number,
          maxLength: 8,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(labelText: 'Approval code', counterText: '', errorText: _error, errorMaxLines: 3),
          onChanged: (_) => setState(() {}),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('bvn-resend'),
            onPressed: _busy
                ? null
                : () => setState(() => _approval = BvnConsent(id: a.id, contacts: a.contacts, expiresAt: a.expiresAt)),
            child: const Text("Didn't get it? Send again"),
          ),
        ),
        const SizedBox(height: 8),
        PrimaryButton(
          key: const Key('bvn-verify'),
          label: 'Verify',
          loading: _busy,
          onPressed: _code.text.length >= 4 && !_busy ? _verify : null,
        ),
      ],
    );
  }
}

class _AddressSheet extends StatefulWidget {
  const _AddressSheet();

  @override
  State<_AddressSheet> createState() => _AddressSheetState();
}

class _AddressSheetState extends State<_AddressSheet> {
  final _address = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final s = await AppScope.of(context).api.submitAddress(_address.text);
      if (mounted) Navigator.of(context).pop(s);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e is ApiException ? e.message : 'Something went wrong. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(24, 0, 24, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Your home address', style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(
              'Where you live now. Our partner checks it, usually within 2 working days.',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 18),
            TextField(
              key: const Key('address'),
              controller: _address,
              autofocus: true,
              minLines: 2,
              maxLines: 3,
              maxLength: 200,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: 'House number, street, town and state',
                errorText: _error,
                counterText: '',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 16),
            PrimaryButton(
              key: const Key('address-submit'),
              label: 'Send for checking',
              loading: _busy,
              onPressed: _address.text.trim().length >= 10 && !_busy ? _submit : null,
            ),
          ],
        ),
      ),
    );
  }
}
