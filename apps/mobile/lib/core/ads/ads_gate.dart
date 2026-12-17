import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/auth/models/multiplayer_user.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/rewards/ads/rewarded_web_stub.dart'
    if (dart.library.js_interop) '../../features/rewards/ads/rewarded_web.dart' as web;
import '../../features/premium/premium_controller.dart';
import 'ads_service.dart';

/// Premium right now (active, period not ended).
final isPremiumProvider = Provider<bool>((ref) => ref.watch(authProvider)?.isPremium ?? false);

/// Turns ads on or off from the signed-in player's Premium status.
///
/// The profile (which carries `premium`) arrives a moment after start-up, so:
/// * the last known Premium expiry is kept on the device and applied at once,
///   so a Premium player never sees a consent form or an ad flash;
/// * without that, "not Premium" is applied only after [settle];
/// * while Premium is remembered, only a loaded profile that says otherwise
///   turns ads back on (not "no user yet" or a placeholder profile).
class AdsGate extends ConsumerStatefulWidget {
  const AdsGate({super.key, required this.child, this.settle = const Duration(seconds: 3)});

  final Widget child;
  final Duration settle;

  @override
  ConsumerState<AdsGate> createState() => _AdsGateState();
}

class _AdsGateState extends ConsumerState<AdsGate> with WidgetsBindingObserver {
  static const _cacheKey = 'premium_until';
  static bool get _android => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Timer? _settle;
  Timer? _expiry;
  bool _settled = false;
  DateTime? _remembered;
  String? _lastUid;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settle = Timer(widget.settle, () {
      _settled = true;
      _apply(ref.read(authProvider));
    });
    unawaited(_loadRemembered());
    ref.listenManual<MultiplayerUser?>(authProvider, (_, user) {
      _apply(user);
      if (_android && user?.uid != _lastUid) {
        _lastUid = user?.uid;
        unawaited(ref.read(premiumControllerProvider.notifier).syncPastPurchases());
      }
    }, fireImmediately: true);
    // Start listening to Google Play at launch, so a purchase that finished
    // while the app was closed (or a delayed payment) is activated right away.
    if (_android) ref.read(premiumControllerProvider);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _android) {
      unawaited(ref.read(premiumControllerProvider.notifier).syncPastPurchases());
      _apply(ref.read(authProvider)); // expiry while in the background
    }
  }

  Future<void> _loadRemembered() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final until = DateTime.tryParse(prefs.getString(_cacheKey) ?? '');
      if (until != null && until.isAfter(DateTime.now())) {
        _remembered = until;
        _apply(ref.read(authProvider));
      }
    } catch (_) {}
  }

  Future<void> _remember(DateTime? until) async {
    _remembered = until;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (until == null) {
        await prefs.remove(_cacheKey);
      } else {
        await prefs.setString(_cacheKey, until.toIso8601String());
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settle?.cancel();
    _expiry?.cancel();
    super.dispose();
  }

  /// A real, loaded profile (not "no user yet" or the placeholder used while
  /// the profile can't be read).
  bool _loaded(MultiplayerUser? user) => user != null && (user.isGuest || user.isProfileComplete || user.isPremium);

  void _apply(MultiplayerUser? user) {
    if (!mounted) return;
    final now = DateTime.now();
    final remembered = _remembered != null && _remembered!.isAfter(now);
    bool premium;
    if (user?.isPremium ?? false) {
      premium = true;
      final ends = user!.premium.expiresAt ?? now.add(const Duration(days: 30));
      if (_remembered != ends) unawaited(_remember(ends));
    } else if (_loaded(user)) {
      premium = false;
      if (_remembered != null) unawaited(_remember(null));
    } else if (remembered) {
      premium = true;
    } else {
      if (!_settled) return;
      premium = false;
    }
    AdsService.instance.setPremium(premium);
    if (!premium && kIsWeb) web.loadWebAds();
    // Bring ads back exactly when a subscription runs out.
    _expiry?.cancel();
    final ends = premium ? (user?.isPremium ?? false ? user!.premium.expiresAt : _remembered) : null;
    if (ends != null) {
      final wait = ends.difference(now);
      if (wait < const Duration(days: 30)) {
        _expiry = Timer(wait + const Duration(seconds: 1), () => _apply(ref.read(authProvider)));
      }
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
