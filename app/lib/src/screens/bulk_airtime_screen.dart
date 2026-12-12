import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/models.dart';
import '../app.dart';
import '../money.dart';
import '../ui/widgets.dart';
import 'send_screen.dart';

/// Airtime for up to 10 numbers at once, with one PIN: family, staff, a
/// team. Each number gets its own payment, so one that fails is refunded on
/// its own and the rest still go.
class BulkAirtimeScreen extends StatefulWidget {
  const BulkAirtimeScreen({super.key});

  static const maxNumbers = 10;

  @override
  State<BulkAirtimeScreen> createState() => _BulkAirtimeScreenState();
}

final _phoneRe = RegExp(r'^0[789][01]\d{8}$');

/// The network a Nigerian number belongs to, from its prefix, or null.
String? networkFor(String phone) {
  if (phone.length < 4) return null;
  final p = phone.substring(0, 4);
  const mtn = {'0803', '0806', '0703', '0706', '0813', '0816', '0810', '0814', '0903', '0906', '0913', '0916', '0704'};
  const airtel = {'0802', '0808', '0708', '0812', '0701', '0902', '0901', '0904', '0907', '0912', '0911'};
  const glo = {'0805', '0807', '0705', '0815', '0811', '0905', '0915'};
  const nine = {'0809', '0818', '0817', '0909', '0908'};
  if (mtn.contains(p)) return 'mtn';
  if (airtel.contains(p)) return 'airtel';
  if (glo.contains(p)) return 'glo';
  if (nine.contains(p)) return '9mobile';
  return null;
}

class _BulkAirtimeScreenState extends State<BulkAirtimeScreen> {
  final _numbers = <TextEditingController>[TextEditingController(), TextEditingController()];
  final _amount = TextEditingController(text: '500');
  List<Biller>? _billers;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_billers != null) return;
    AppScope.of(context).api.billers().then((all) {
      if (mounted) setState(() => _billers = all.where((b) => b.category == BillCategory.airtime).toList());
    }, onError: (_) {});
  }

  @override
  void dispose() {
    for (final c in _numbers) {
      c.dispose();
    }
    _amount.dispose();
    super.dispose();
  }

  Biller? _billerFor(String phone) {
    final net = networkFor(phone);
    return _billers?.where((b) => b.id == '$net-airtime').firstOrNull;
  }

  List<String> get _valid => [
    for (final c in _numbers)
      if (_phoneRe.hasMatch(c.text.trim()) && _billerFor(c.text.trim()) != null) c.text.trim(),
  ];

  Future<void> _continue() async {
    final amount = parseNaira(_amount.text)!;
    final phones = _valid;
    final api = AppScope.of(context).api;
    final cashback = phones.fold(0, (a, p) => a + _billerFor(p)!.cashback(amount));
    final results = await showModalBottomSheet<List<BillPayment>>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ConfirmSheet<List<BillPayment>>(
        title: 'Airtime for ${phones.length} numbers',
        avatar: 'Airtime',
        headline: formatNaira(amount * phones.length),
        rows: [
          for (final p in phones) (p, '${_billerFor(p)!.name} · ${formatNaira(amount)}'),
          ('Fee', 'Free'),
          if (cashback > 0) ('Cashback', '+${formatNaira(cashback)}'),
          ('Total', formatNaira(amount * phones.length)),
        ],
        footnote: "Each number is its own payment: if one fails, that one's money comes straight back.",
        action: (pin, key) async {
          final out = <BillPayment>[];
          for (var i = 0; i < phones.length; i++) {
            out.add(
              await api.payBill(
                billerId: _billerFor(phones[i])!.id,
                customer: phones[i],
                amount: amount,
                pin: pin,
                idempotencyKey: '$key-$i',
              ),
            );
          }
          return out;
        },
      ),
    );
    if (results == null || !mounted) return;
    await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => _BulkDone(results: results)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final amount = parseNaira(_amount.text);
    final valid = _valid;
    final ready = amount != null && amount >= 5000 && amount <= 5000000 && valid.isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('Airtime for many')),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                children: [
                  Text(
                    'Top up family, staff or your team in one go. We find each network for you.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  Text('Amount for each number', style: theme.textTheme.labelMedium),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('bulk-amount'),
                    controller: _amount,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(prefixText: '₦ '),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 16),
                  Text('Phone numbers', style: theme.textTheme.labelMedium),
                  for (var i = 0; i < _numbers.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: TextField(
                        key: Key('bulk-phone-$i'),
                        controller: _numbers[i],
                        keyboardType: TextInputType.phone,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(11)],
                        decoration: InputDecoration(
                          hintText: '0803 123 4567',
                          prefixIcon: const Icon(Icons.phone_android_rounded),
                          suffixText: _billerFor(_numbers[i].text.trim())?.name,
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  if (_numbers.length < BulkAirtimeScreen.maxNumbers)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const Key('bulk-add'),
                        onPressed: () => setState(() => _numbers.add(TextEditingController())),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('Add a number'),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: PrimaryButton(
                key: const Key('bulk-continue'),
                label: ready ? 'Pay ${formatNaira(amount * valid.length)}' : 'Continue',
                onPressed: ready ? _continue : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BulkDone extends StatelessWidget {
  const _BulkDone({required this.results});

  final List<BillPayment> results;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ok = results.where((p) => p.status == BillStatus.success).length;
    return Scaffold(
      appBar: AppBar(title: const Text('Airtime sent'), automaticallyImplyLeading: false),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text(
              ok == results.length ? 'All $ok numbers topped up' : '$ok of ${results.length} numbers topped up',
              key: const Key('bulk-result'),
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            for (final p in results)
              ListTile(
                leading: Icon(
                  p.status == BillStatus.success ? Icons.check_circle_rounded : Icons.undo_rounded,
                  color: p.status == BillStatus.success ? theme.colorScheme.primary : theme.colorScheme.error,
                ),
                title: Text('${p.billerName} · ${p.customer}'),
                subtitle: Text(
                  p.status == BillStatus.success
                      ? formatNaira(p.amount)
                      : p.status == BillStatus.refunded
                      ? "Didn't go through. ${formatNaira(p.amount)} is back in your wallet."
                      : 'Waiting for the network',
                ),
              ),
            const SizedBox(height: 16),
            PrimaryButton(key: const Key('done'), label: 'Done', onPressed: () => Navigator.of(context).pop()),
          ],
        ),
      ),
    );
  }
}
