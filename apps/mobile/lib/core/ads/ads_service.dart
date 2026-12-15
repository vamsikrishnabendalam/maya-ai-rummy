import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import '../../features/rewards/ads/rewarded_ad_player.dart';

/// AdMob wiring: consent (UMP), SDK start-up, interstitial pacing.
///
/// Ad unit IDs come from `--dart-define` at build time and default to Google's
/// sample units, which only ever serve test ads:
///
///   flutter build appbundle --release \
///     --dart-define=ADMOB_BANNER_ID=ca-app-pub-xxx/yyy \
///     --dart-define=ADMOB_INTERSTITIAL_ID=ca-app-pub-xxx/zzz \
///     --dart-define=ADMOB_REWARDED_ID=ca-app-pub-xxx/www
class AdsService {
  AdsService._();
  static final AdsService instance = AdsService._();

  static const bannerUnitId = String.fromEnvironment('ADMOB_BANNER_ID',
      defaultValue: 'ca-app-pub-3940256099942544/6300978111');
  static const interstitialUnitId = String.fromEnvironment('ADMOB_INTERSTITIAL_ID',
      defaultValue: 'ca-app-pub-3940256099942544/1033173712');
  static const rewardedUnitId = String.fromEnvironment('ADMOB_REWARDED_ID',
      defaultValue: 'ca-app-pub-3940256099942544/5224354917');

  /// Minimum gap between interstitials. Showing them more often hurts retention
  /// and risks AdMob policy strikes.
  static const interstitialCooldown = Duration(minutes: 4);

  /// Ads run only in the Android/iOS apps; the web build has no AdMob SDK.
  static bool get supported =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  final ValueNotifier<bool> ready = ValueNotifier<bool>(false);

  /// Premium players see no ads. Set by [AdsGate] from the player's profile.
  final ValueNotifier<bool> premium = ValueNotifier<bool>(false);

  /// Whether banners and interstitials may show now.
  bool get adsAllowed => ready.value && !premium.value;

  /// Applies the player's premium status: turning premium on drops any
  /// loaded interstitial; turning it off starts the ad SDK if needed.
  void setPremium(bool value) {
    premium.value = value;
    if (value) {
      _interstitial?.dispose();
      _interstitial = null;
    } else if (!ready.value) {
      unawaited(initialize());
    } else {
      _loadInterstitial();
    }
  }
  final ValueNotifier<bool> privacyOptionsRequired = ValueNotifier<bool>(false);

  bool _starting = false;
  InterstitialAd? _interstitial;
  RewardedAd? _rewarded;
  Completer<RewardedAd?>? _rewardedLoading;
  DateTime? _lastInterstitialAt;
  // Count the session start as an ad so the first interstitial never shows
  // right after the player opens the app.
  final DateTime _sessionStart = DateTime.now();

  /// Gathers consent where the law requires it, then starts the SDK.
  /// Safe to call more than once; never throws.
  Future<void> initialize({bool forRewarded = false}) async {
    if (!supported || _starting || ready.value) return;
    // Premium players don't need the SDK (or its consent form) unless they
    // choose to watch a reward video.
    if (premium.value && !forRewarded) return;
    _starting = true;
    try {
      final consentDone = Completer<void>();
      ConsentInformation.instance.requestConsentInfoUpdate(
        ConsentRequestParameters(),
        () async {
          await ConsentForm.loadAndShowConsentFormIfRequired((FormError? error) {
            if (error != null) debugPrint('[Ads] Consent form: ${error.message}');
            if (!consentDone.isCompleted) consentDone.complete();
          });
        },
        (FormError error) {
          debugPrint('[Ads] Consent info update failed: ${error.message}');
          if (!consentDone.isCompleted) consentDone.complete();
        },
      );
      await consentDone.future;
      privacyOptionsRequired.value = await ConsentInformation.instance.getPrivacyOptionsRequirementStatus() ==
          PrivacyOptionsRequirementStatus.required;
      // A previous session's consent still counts if this update failed.
      if (!await ConsentInformation.instance.canRequestAds()) return;
      await MobileAds.instance.initialize();
      ready.value = true;
      if (!premium.value) _loadInterstitial();
      unawaited(_loadRewarded());
    } catch (e) {
      debugPrint('[Ads] Initialization skipped: $e');
    } finally {
      _starting = false;
    }
  }

  /// Opens Google's privacy options form so players can change their consent.
  Future<void> showPrivacyOptions() async {
    if (!supported) return;
    await ConsentForm.showPrivacyOptionsForm((FormError? error) {
      if (error != null) debugPrint('[Ads] Privacy options: ${error.message}');
    });
  }

  void _loadInterstitial() {
    if (!ready.value || premium.value || _interstitial != null) return;
    InterstitialAd.load(
      adUnitId: interstitialUnitId,
      request: const AdRequest(),
      adLoadCallback: InterstitialAdLoadCallback(
        onAdLoaded: (ad) => _interstitial = ad,
        onAdFailedToLoad: (error) => debugPrint('[Ads] Interstitial failed to load: ${error.message}'),
      ),
    );
  }

  /// Loads a rewarded video unless one is loaded or loading. Completes with
  /// the ad, or null if none could be loaded.
  Future<RewardedAd?> _loadRewarded() {
    if (_rewarded != null) return Future.value(_rewarded);
    final pending = _rewardedLoading;
    if (pending != null) return pending.future;
    final loading = Completer<RewardedAd?>();
    _rewardedLoading = loading;
    RewardedAd.load(
      adUnitId: rewardedUnitId,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) {
          _rewarded = ad;
          _rewardedLoading = null;
          loading.complete(ad);
        },
        onAdFailedToLoad: (error) {
          debugPrint('[Ads] Rewarded failed to load: ${error.message}');
          _rewardedLoading = null;
          loading.complete(null);
        },
      ),
    );
    return loading.future;
  }

  /// Shows a rewarded video. [uid] and [sessionId] go to AdMob's server-side
  /// verification callback, which credits the coins on our server.
  Future<RewardedOutcome> showRewarded({required String uid, required String sessionId}) async {
    if (!supported) return RewardedOutcome.unavailable;
    if (!ready.value) await initialize(forRewarded: true);
    if (!ready.value) return RewardedOutcome.unavailable;
    final ad = await _loadRewarded().timeout(const Duration(seconds: 15), onTimeout: () => null);
    if (ad == null) return RewardedOutcome.unavailable;
    _rewarded = null;
    var earned = false;
    var failedToShow = false;
    final closed = Completer<void>();
    void done(Ad ad) {
      ad.dispose();
      unawaited(_loadRewarded());
      if (!closed.isCompleted) closed.complete();
    }

    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdDismissedFullScreenContent: done,
      onAdFailedToShowFullScreenContent: (ad, error) {
        debugPrint('[Ads] Rewarded failed to show: ${error.message}');
        failedToShow = true;
        done(ad);
      },
    );
    try {
      await ad.setServerSideOptions(ServerSideVerificationOptions(userId: uid, customData: sessionId));
      await ad.show(onUserEarnedReward: (_, __) => earned = true);
    } catch (e) {
      debugPrint('[Ads] Rewarded show threw: $e');
      done(ad);
      return RewardedOutcome.unavailable;
    }
    await closed.future.timeout(const Duration(minutes: 3), onTimeout: () {});
    if (earned) return RewardedOutcome.earned;
    return failedToShow ? RewardedOutcome.unavailable : RewardedOutcome.dismissed;
  }

  /// Shows an interstitial at a natural break (after a match, never mid-hand)
  /// if one is loaded and the cooldown has passed. Returns when the ad closes,
  /// or immediately when no ad is shown.
  Future<void> maybeShowInterstitial() async {
    final ad = _interstitial;
    if (!adsAllowed || ad == null) return;
    final now = DateTime.now();
    final last = _lastInterstitialAt ?? _sessionStart;
    if (now.difference(last) < interstitialCooldown) return;
    _interstitial = null;
    _lastInterstitialAt = now;
    final closed = Completer<void>();
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdDismissedFullScreenContent: (ad) {
        ad.dispose();
        _loadInterstitial();
        if (!closed.isCompleted) closed.complete();
      },
      onAdFailedToShowFullScreenContent: (ad, error) {
        debugPrint('[Ads] Interstitial failed to show: ${error.message}');
        ad.dispose();
        _loadInterstitial();
        if (!closed.isCompleted) closed.complete();
      },
    );
    try {
      await ad.show();
    } catch (e) {
      debugPrint('[Ads] Interstitial show threw: $e');
      ad.dispose();
      _loadInterstitial();
      return;
    }
    // Never let a stuck ad block the game flow that awaits it.
    await closed.future
        .timeout(const Duration(seconds: 90), onTimeout: () {});
  }
}
