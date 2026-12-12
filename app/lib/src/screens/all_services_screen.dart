import 'package:flutter/material.dart';

import '../api/models.dart';
import '../app.dart';
import '../pay_code.dart';
import '../ui/theme.dart';
import 'bills_screens.dart';
import 'bulk_airtime_screen.dart';
import 'circle_screens.dart';
import 'earnings_screen.dart';
import 'insights_screen.dart';
import 'invite_screen.dart';
import 'avora_pay_screens.dart';
import 'receive_sheet.dart';
import 'schedule_screens.dart';
import 'send_screen.dart';
import 'split_screens.dart';
import 'tap_screens.dart';

/// One thing the app can do, for the All services screen.
class Service {
  const Service(this.id, this.label, this.icon, this.section, this.open, {this.keywords = ''});

  final String id;
  final String label;
  final IconData icon;
  final String section;
  final void Function(BuildContext context) open;
  final String keywords; // extra words people search for

  bool matches(String q) =>
      q.isEmpty || label.toLowerCase().contains(q) || keywords.contains(q) || section.toLowerCase().contains(q);
}

void _push(BuildContext context, Widget page) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

/// Everything, grouped and searchable, with the last few used on top.
class AllServicesScreen extends StatefulWidget {
  const AllServicesScreen({super.key, required this.accountNumber, this.tag = ''});

  final String? accountNumber;
  final String tag; // the user's @tag, without the @, for pay codes

  @override
  State<AllServicesScreen> createState() => _AllServicesScreenState();
}

class _AllServicesScreenState extends State<AllServicesScreen> {
  String _q = '';

  List<Service> get _services {
    final acct = widget.accountNumber;
    void bills(BuildContext c, BillCategory cat) => _push(c, BillerScreen(category: cat));
    return [
      Service(
        'avora',
        'To Avora',
        Icons.bolt_rounded,
        'Send and receive',
        (c) => _push(c, const AvoraPayScreen()),
        keywords: 'tag free instant friend',
      ),
      Service(
        'bank',
        'To bank',
        Icons.account_balance_outlined,
        'Send and receive',
        (c) => _push(c, const SendScreen()),
        keywords: 'transfer nip',
      ),
      if (acct != null) ...[
        Service(
          'receive',
          'Receive money',
          Icons.south_west_rounded,
          'Send and receive',
          (c) => showReceiveSheet(c, acct, tag: widget.tag),
          keywords: 'add fund account number qr',
        ),
        Service(
          'request',
          'Request money',
          Icons.request_page_outlined,
          'Send and receive',
          (c) => _push(c, RequestMoneyScreen(accountNumber: acct, tag: widget.tag)),
          keywords: 'ask',
        ),
      ],
      Service(
        'scan',
        'Scan to pay',
        Icons.qr_code_scanner_rounded,
        'Send and receive',
        (c) => _push(c, const ScanScreen()),
        keywords: 'qr',
      ),
      Service(
        'tap',
        'Tap to pay',
        Icons.contactless_rounded,
        'Send and receive',
        (c) => _push(c, const TapToPayScreen()),
        keywords: 'nfc contactless sticker phone',
      ),
      if (acct != null)
        Service(
          'sticker',
          'Tap-to-pay sticker for your shop',
          Icons.nfc_rounded,
          'Send and receive',
          (c) => _push(
            c,
            TapStickerScreen(
              code: PayCode(bankCode: PayCode.partnerBank, accountNumber: acct, tag: widget.tag),
            ),
          ),
          keywords: 'nfc write shop counter business',
        ),
      Service(
        'split',
        'Split a bill',
        Icons.call_split_rounded,
        'Send and receive',
        (c) => _push(c, const SplitsScreen()),
        keywords: 'share friends',
      ),
      Service(
        'airtime',
        'Airtime',
        Icons.phone_android_rounded,
        'Bills',
        (c) => bills(c, BillCategory.airtime),
        keywords: 'recharge mtn glo airtel 9mobile cashback',
      ),
      Service(
        'data',
        'Data',
        Icons.wifi_rounded,
        'Bills',
        (c) => bills(c, BillCategory.data),
        keywords: 'bundle internet cashback',
      ),
      Service(
        'electricity',
        'Electricity',
        Icons.lightbulb_outline_rounded,
        'Bills',
        (c) => bills(c, BillCategory.electricity),
        keywords: 'light nepa meter token disco prepaid',
      ),
      Service(
        'tv',
        'TV',
        Icons.tv_rounded,
        'Bills',
        (c) => bills(c, BillCategory.tv),
        keywords: 'dstv gotv startimes cable',
      ),
      Service(
        'internet',
        'Internet',
        Icons.router_rounded,
        'Bills',
        (c) => bills(c, BillCategory.internet),
        keywords: 'spectranet smile broadband',
      ),
      Service(
        'education',
        'Exam PINs',
        Icons.school_rounded,
        'Bills',
        (c) => bills(c, BillCategory.education),
        keywords: 'waec neco jamb school',
      ),
      Service(
        'betting',
        'Betting',
        Icons.sports_soccer_rounded,
        'Bills',
        (c) => bills(c, BillCategory.betting),
        keywords: 'bet9ja sportybet fund wallet',
      ),
      Service(
        'water',
        'Water',
        Icons.water_drop_outlined,
        'Bills',
        (c) => bills(c, BillCategory.water),
        keywords: 'water board bill',
      ),
      Service(
        'transport',
        'Tolls and transit',
        Icons.directions_car_outlined,
        'Bills',
        (c) => bills(c, BillCategory.transport),
        keywords: 'lcc toll lekki cowry bus brt transport',
      ),
      Service(
        'government',
        'Government and tax',
        Icons.account_balance_rounded,
        'Bills',
        (c) => bills(c, BillCategory.government),
        keywords: 'remita rrr tax lirs firs fees levy',
      ),
      Service(
        'insurance',
        'Insurance',
        Icons.health_and_safety_outlined,
        'Bills',
        (c) => bills(c, BillCategory.insurance),
        keywords: 'motor car third party phone cover gadget',
      ),
      Service(
        'bulk-airtime',
        'Airtime for many',
        Icons.groups_rounded,
        'Bills',
        (c) => _push(c, const BulkAirtimeScreen()),
        keywords: 'family staff bulk group airtime',
      ),
      Service(
        'circles',
        'Savings circles',
        Icons.diversity_3_rounded,
        'Save and grow',
        (c) => _push(c, const CirclesScreen()),
        keywords: 'ajo esusu adashe contribution thrift group',
      ),
      Service(
        'schedules',
        'Scheduled payments',
        Icons.event_repeat_rounded,
        'Save and grow',
        (c) => _push(c, const SchedulesScreen()),
        keywords: 'autosave recurring standing order rent',
      ),
      Service(
        'insights',
        'Spending and budgets',
        Icons.insights_rounded,
        'Save and grow',
        (c) => _push(c, const InsightsScreen()),
        keywords: 'budget analytics',
      ),
      Service(
        'earnings',
        'What Avora paid you',
        Icons.savings_outlined,
        'Rewards',
        (c) => _push(c, const EarningsScreen()),
        keywords: 'cashback rewards profit bonus earned',
      ),
      Service(
        'invite',
        'Invite friends',
        Icons.card_giftcard_rounded,
        'Rewards',
        (c) => _push(c, const InviteScreen()),
        keywords: 'refer referral bonus',
      ),
    ];
  }

  void _open(Service s) {
    AppScope.of(context).preferences.usedService(s.id);
    s.open(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final all = _services;
    final q = _q.toLowerCase();
    final found = all.where((s) => s.matches(q)).toList();
    final sections = <String, List<Service>>{};
    for (final s in found) {
      sections.putIfAbsent(s.section, () => []).add(s);
    }
    final recent = [for (final id in AppScope.of(context).preferences.recentServices) ...all.where((s) => s.id == id)];
    return Scaffold(
      appBar: AppBar(title: const Text('All services')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          TextField(
            key: const Key('services-search'),
            decoration: const InputDecoration(
              hintText: 'Search, e.g. "ajo" or "light"',
              prefixIcon: Icon(Icons.search_rounded),
            ),
            onChanged: (v) => setState(() => _q = v.trim()),
          ),
          if (q.isEmpty && recent.isNotEmpty) _Section(title: 'Recently used', services: recent, onTap: _open),
          for (final e in sections.entries) _Section(title: e.key, services: e.value, onTap: _open),
          if (found.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text('Nothing matches "$_q".', textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
            ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.services, required this.onTap});

  final String title;
  final List<Service> services;
  final void Function(Service) onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 14, 8, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(title, style: theme.textTheme.titleSmall),
              ),
              const SizedBox(height: 8),
              GridView.count(
                crossAxisCount: 4,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                childAspectRatio: 0.8,
                children: [
                  for (final s in services)
                    InkWell(
                      key: Key('service-${s.id}${title == 'Recently used' ? '-recent' : ''}'),
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => onTap(s),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              color: Brand.service(s.id).withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(s.icon, color: Brand.service(s.id)),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            s.label,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
