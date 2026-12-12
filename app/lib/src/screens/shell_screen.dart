import 'dart:async';

import 'package:flutter/material.dart';

import '../api/models.dart';
import '../app.dart';
import 'activity_tab.dart';
import 'cards_tab.dart';
import 'home_tab.dart';
import 'profile_tab.dart';
import 'rewards_tab.dart';
import 'savings_screens.dart';
import 'tap_screens.dart';

/// The signed-in app: Home, Rewards, Savings, Cards and Me tabs sharing one
/// copy of the wallet and statement. Activity opens from Home and Me.
class ShellScreen extends StatefulWidget {
  const ShellScreen({super.key});

  @override
  State<ShellScreen> createState() => ShellScreenState();
}

class ShellScreenState extends State<ShellScreen> {
  int _tab = 0;
  final _savings = GlobalKey<SavingsTabState>();
  final _cards = GlobalKey<CardsTabState>();
  final _rewards = GlobalKey<RewardsTabState>();
  Wallet? wallet;
  List<StatementLine> lines = const [];
  int unread = 0;
  Profile? profile;
  int tier = 1;
  bool loading = true;
  Object? error;

  bool _started = false;
  StreamSubscription<String>? _taps;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    // Show what Home looked like last time straight away, then refresh.
    final cached = AppScope.of(context).preferences.cachedHome;
    if (cached != null) {
      wallet = cached.$1;
      lines = cached.$2;
      loading = false;
    }
    refresh();
    // An Avora sticker tapped with the app closed, or while it's open on
    // another screen: go straight to paying it.
    final nfc = AppScope.of(context).nfc;
    _taps = nfc.launches.listen((t) {
      if (mounted) openTappedCode(context, t);
    });
    nfc.takeLaunch().then((t) {
      if (t != null && mounted) openTappedCode(context, t);
    });
  }

  @override
  void dispose() {
    _taps?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    final scope = AppScope.of(context);
    final api = scope.api;
    // All four in parallel: one round trip instead of three. The bell and
    // the tier are extras, so Home still shows if they fail.
    final unreadF = api.notifications().then((n) => n.$2, onError: (_) => unread);
    final tierF = api.kycStatus().then((s) => s.tier, onError: (_) => tier);
    final profileF = api.profile().then<Profile?>((p) => p, onError: (_) => profile);
    try {
      final (w, l) = await (api.wallet(), api.statement()).wait;
      final unreadNow = await unreadF;
      final tierNow = await tierF;
      final profileNow = await profileF;
      if (!mounted) return;
      setState(() {
        wallet = w;
        lines = l;
        unread = unreadNow;
        tier = tierNow;
        profile = profileNow;
        error = null;
        loading = false;
      });
      scope.preferences.cacheHome(w, l);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        error = e;
        loading = false;
      });
    }
  }

  static const homeTab = 0, rewardsTab = 1, savingsTab = 2, cardsTab = 3, meTab = 4;

  void showTab(int i) {
    setState(() => _tab = i);
    if (i == savingsTab) _savings.currentState?.refresh();
    if (i == cardsTab) _cards.currentState?.refresh();
    if (i == rewardsTab) _rewards.currentState?.refresh();
  }

  /// Every statement line, as its own page.
  Future<void> openActivity() async {
    await refresh();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('Activity')),
          body: ListenableBuilder(
            listenable: _changes,
            builder: (_, _) => ActivityTab(shell: this),
          ),
        ),
      ),
    );
  }

  // Bumped on every rebuild, so the Activity page shows fresh lines.
  final _changes = ValueNotifier(0);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _changes.value++;
  }

  @override
  void dispose() {
    _changes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          HomeTab(shell: this),
          RewardsTab(key: _rewards, shell: this),
          SavingsTab(key: _savings, shell: this),
          CardsTab(key: _cards, shell: this),
          ProfileTab(shell: this),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: showTab,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home_rounded), label: 'Home'),
          NavigationDestination(
            icon: Icon(Icons.card_giftcard_outlined),
            selectedIcon: Icon(Icons.card_giftcard_rounded),
            label: 'Rewards',
          ),
          NavigationDestination(
            icon: Icon(Icons.savings_outlined),
            selectedIcon: Icon(Icons.savings_rounded),
            label: 'Savings',
          ),
          NavigationDestination(
            icon: Icon(Icons.credit_card_outlined),
            selectedIcon: Icon(Icons.credit_card_rounded),
            label: 'Cards',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline_rounded),
            selectedIcon: Icon(Icons.person_rounded),
            label: 'Me',
          ),
        ],
      ),
    );
  }
}
