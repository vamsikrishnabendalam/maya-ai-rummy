import 'dart:async';
import 'dart:convert';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';

import '../../core/config/firebase_config.dart';
import '../auth/providers/auth_provider.dart';

/// Google Play subscription product (Play Console → Monetize → Subscriptions)
/// with base plans "monthly" and "yearly".
const premiumSubscriptionId = 'maya_premium';
const premiumPackageName = 'com.maya.rummy.maya_ai_rummy_mobile';

/// The account id sent to Google with a purchase; the server checks it so a
/// purchase can't unlock another account. Must match functions/premium.js.
String premiumAccountId(String uid) => sha256.convert(utf8.encode('maya:$uid')).toString();

/// One way to pay: a base plan with its local price.
class PremiumOffer {
  const PremiumOffer({required this.basePlanId, required this.price, required this.yearly, this.details});

  final String basePlanId;

  /// Formatted by Google Play in the player's currency, e.g. "₹99.00".
  final String price;
  final bool yearly;
  final Object? details;
}

enum StorePurchaseStatus { pending, purchased, restored, error, canceled }

class StorePurchase {
  const StorePurchase({
    required this.status,
    this.token = '',
    this.productId = '',
    this.error,
    this.raw,
    this.acknowledged = false,
  });

  final StorePurchaseStatus status;

  /// Already acknowledged with Google (so it is safe from auto-refund).
  final bool acknowledged;
  final String token;
  final String productId;
  final String? error;
  final Object? raw;
}

/// The store, behind an interface so the flow can be tested.
abstract class PremiumStore {
  Future<bool> isAvailable();
  Future<List<PremiumOffer>> loadOffers();
  Future<bool> buy(PremiumOffer offer, {required String accountId});
  Future<void> restore({required String accountId});

  /// Subscriptions Google Play holds for this device's Google account.
  Future<List<StorePurchase>> pastPurchases();
  Stream<List<StorePurchase>> get purchases;
  Future<void> complete(StorePurchase purchase);
}

abstract class PremiumVerifier {
  /// Sends the purchase token to the server; returns the saved status.
  Future<Map<String, dynamic>> verify(String purchaseToken);
}

class FirebasePremiumVerifier implements PremiumVerifier {
  @override
  Future<Map<String, dynamic>> verify(String purchaseToken) async {
    if (!FirebaseConfig.isInitialized) {
      throw FirebaseFunctionsException(code: 'unavailable', message: 'No connection to the server.');
    }
    final reply = await FirebaseFunctions.instance
        .httpsCallable('verifyPlayPurchase', options: HttpsCallableOptions(timeout: const Duration(seconds: 30)))
        .call<Map<String, dynamic>>({'purchaseToken': purchaseToken});
    return Map<String, dynamic>.from(reply.data);
  }
}

/// Google Play through the in_app_purchase plugin (Android only).
class PlayPremiumStore implements PremiumStore {
  final InAppPurchase _iap = InAppPurchase.instance;

  @override
  Future<bool> isAvailable() async =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android && await _iap.isAvailable();

  @override
  Future<List<PremiumOffer>> loadOffers() async {
    final response = await _iap.queryProductDetails({premiumSubscriptionId});
    final offers = <PremiumOffer>[];
    for (final details in response.productDetails.whereType<GooglePlayProductDetails>()) {
      final index = details.subscriptionIndex;
      final all = details.productDetails.subscriptionOfferDetails;
      if (index == null || all == null) continue;
      final offer = all[index];
      // Base plans only; promotional offers can be added later.
      if (offer.offerId != null) continue;
      final period = offer.pricingPhases.last.billingPeriod; // e.g. P1M, P1Y
      offers.add(PremiumOffer(
        basePlanId: offer.basePlanId,
        price: offer.pricingPhases.last.formattedPrice,
        yearly: period.endsWith('Y') || offer.basePlanId.contains('year'),
        details: details,
      ));
    }
    return offers;
  }

  @override
  Future<bool> buy(PremiumOffer offer, {required String accountId}) {
    final details = offer.details! as GooglePlayProductDetails;
    return _iap.buyNonConsumable(
      purchaseParam: GooglePlayPurchaseParam(productDetails: details, applicationUserName: accountId),
    );
  }

  @override
  Future<void> restore({required String accountId}) => _iap.restorePurchases(applicationUserName: accountId);

  @override
  Future<List<StorePurchase>> pastPurchases() async {
    final addition = _iap.getPlatformAddition<InAppPurchaseAndroidPlatformAddition>();
    final response = await addition.queryPastPurchases();
    if (response.error != null) throw StateError(response.error!.message);
    return response.pastPurchases.map(_map).toList();
  }

  static StorePurchase _map(PurchaseDetails p) {
    final google = p is GooglePlayPurchaseDetails ? p.billingClientPurchase : null;
    // The plugin reports restored purchases as "restored" even while the
    // payment is still pending; trust Google's own purchase state.
    final pending = google?.purchaseState == PurchaseStateWrapper.pending;
    return StorePurchase(
      status: pending
          ? StorePurchaseStatus.pending
          : switch (p.status) {
              PurchaseStatus.pending => StorePurchaseStatus.pending,
              PurchaseStatus.purchased => StorePurchaseStatus.purchased,
              PurchaseStatus.restored => StorePurchaseStatus.restored,
              PurchaseStatus.error => StorePurchaseStatus.error,
              PurchaseStatus.canceled => StorePurchaseStatus.canceled,
            },
      token: p.verificationData.serverVerificationData,
      productId: p.productID,
      error: p.error?.message,
      raw: p,
      acknowledged: google?.isAcknowledged ?? false,
    );
  }

  @override
  Stream<List<StorePurchase>> get purchases => _iap.purchaseStream.map((list) => list.map(_map).toList());

  @override
  Future<void> complete(StorePurchase purchase) async {
    final raw = purchase.raw;
    if (raw is PurchaseDetails && raw.pendingCompletePurchase) await _iap.completePurchase(raw);
  }
}

enum PremiumPhase { loading, ready, unavailable, purchasing, verifying, done }

class PremiumState {
  const PremiumState({this.phase = PremiumPhase.loading, this.offers = const [], this.message});

  final PremiumPhase phase;
  final List<PremiumOffer> offers;
  final String? message;

  bool get busy => phase == PremiumPhase.purchasing || phase == PremiumPhase.verifying;

  PremiumState copyWith({PremiumPhase? phase, List<PremiumOffer>? offers, String? message, bool clearMessage = false}) =>
      PremiumState(
        phase: phase ?? this.phase,
        offers: offers ?? this.offers,
        message: clearMessage ? null : (message ?? this.message),
      );
}

class PremiumController extends StateNotifier<PremiumState> {
  PremiumController({
    required PremiumStore store,
    required PremiumVerifier verifier,
    required String? Function() currentUid,
    bool Function()? isPremium,
  })  : _store = store,
        _verifier = verifier,
        _currentUid = currentUid,
        _isPremium = isPremium ?? (() => false),
        super(const PremiumState());

  final PremiumStore _store;
  final PremiumVerifier _verifier;
  final String? Function() _currentUid;
  final bool Function() _isPremium;
  bool _available = false;
  bool _syncing = false;
  StreamSubscription<List<StorePurchase>>? _sub;

  /// Starts listening for purchases (including ones finished while the app
  /// was closed) and loads the offers. Call once, at app start.
  Future<void> start() async {
    if (_sub != null) return;
    if (!await _store.isAvailable()) {
      _set(state.copyWith(phase: PremiumPhase.unavailable));
      return;
    }
    _available = true;
    _sub = _store.purchases.listen(_onPurchases, onError: (_) {});
    await loadOffers();
    await syncPastPurchases();
  }

  /// Catches purchases whose activation didn't finish (app closed, no
  /// network, delayed payment): Google refunds subscriptions that aren't
  /// acknowledged within 3 days. Also re-checks when the profile says the
  /// player isn't Premium but Google still has a subscription. Runs at start,
  /// on sign-in and when the app comes back to the foreground.
  Future<void> syncPastPurchases() async {
    if (!_available || _syncing || _currentUid() == null) return;
    _syncing = true;
    try {
      final past = await _store.pastPurchases();
      for (final purchase in past) {
        if (purchase.productId != premiumSubscriptionId || purchase.status == StorePurchaseStatus.pending) continue;
        if (!purchase.acknowledged || !_isPremium()) await _verify(purchase, quiet: true);
      }
    } catch (_) {
      // Try again next time.
    } finally {
      _syncing = false;
    }
  }

  /// "Try again" after Google Play was unavailable.
  Future<void> retry() async {
    _set(state.copyWith(phase: PremiumPhase.loading, clearMessage: true));
    if (_sub == null) {
      await start();
    } else {
      await loadOffers();
    }
  }

  Future<void> loadOffers() async {
    try {
      // Monthly first, then yearly.
      final offers = [...await _store.loadOffers()]..sort((a, b) => (a.yearly ? 1 : 0).compareTo(b.yearly ? 1 : 0));
      _set(state.copyWith(
        phase: offers.isEmpty ? PremiumPhase.unavailable : PremiumPhase.ready,
        offers: offers,
      ));
    } catch (_) {
      _set(state.copyWith(phase: PremiumPhase.unavailable));
    }
  }

  Future<void> buy(PremiumOffer offer) async {
    final uid = _currentUid();
    if (uid == null) {
      _set(state.copyWith(message: 'Sign in with Google before subscribing, so Premium is saved to your account.'));
      return;
    }
    if (state.busy) return;
    _set(state.copyWith(phase: PremiumPhase.purchasing, clearMessage: true));
    try {
      final launched = await _store.buy(offer, accountId: premiumAccountId(uid));
      if (!launched) _set(state.copyWith(phase: PremiumPhase.ready, message: 'Google Play could not start the purchase.'));
    } catch (error) {
      _set(state.copyWith(phase: PremiumPhase.ready, message: 'Google Play could not start the purchase.'));
    }
  }

  Future<void> restore() async {
    final uid = _currentUid();
    if (uid == null) {
      _set(state.copyWith(message: 'Sign in with the account you subscribed with, then restore.'));
      return;
    }
    if (state.busy) return;
    _set(state.copyWith(phase: PremiumPhase.verifying, clearMessage: true));
    try {
      final mine = (await _store.pastPurchases()).where((p) => p.productId == premiumSubscriptionId).toList();
      if (mine.isEmpty) {
        _set(state.copyWith(phase: PremiumPhase.ready, message: 'No Premium subscription found on this Google account.'));
        return;
      }
      for (final purchase in mine) {
        if (purchase.status == StorePurchaseStatus.pending) {
          _set(state.copyWith(phase: PremiumPhase.ready, message: 'Your payment is still pending with Google Play.'));
        } else {
          await _verify(purchase);
        }
      }
    } catch (_) {
      _set(state.copyWith(phase: PremiumPhase.ready, message: 'Could not reach Google Play. Try again.'));
    }
  }

  Future<void> _onPurchases(List<StorePurchase> list) async {
    for (final purchase in list) {
      if (purchase.productId != premiumSubscriptionId) continue;
      switch (purchase.status) {
        case StorePurchaseStatus.pending:
          _set(state.copyWith(phase: PremiumPhase.verifying, message: 'Payment pending. Premium starts once Google confirms it.'));
        case StorePurchaseStatus.canceled:
          _set(state.copyWith(phase: PremiumPhase.ready));
        case StorePurchaseStatus.error:
          _set(state.copyWith(phase: PremiumPhase.ready, message: purchase.error ?? 'The purchase did not go through.'));
        case StorePurchaseStatus.purchased:
        case StorePurchaseStatus.restored:
          await _verify(purchase);
      }
    }
  }

  Future<void> _verify(StorePurchase purchase, {bool quiet = false}) async {
    if (!quiet) _set(state.copyWith(phase: PremiumPhase.verifying, clearMessage: true));
    try {
      final reply = await _verifier.verify(purchase.token);
      final premium = reply['premium'] as Map?;
      final active = premium?['active'] == true;
      final pending = premium?['state'] == 'SUBSCRIPTION_STATE_PENDING';
      // The server has checked ownership; acknowledging here too means one
      // failed acknowledge on either side never costs the player a refund.
      if (!pending) {
        try {
          await _store.complete(purchase);
        } catch (_) {}
      }
      if (quiet && !active) return;
      _set(state.copyWith(
        phase: active ? PremiumPhase.done : PremiumPhase.ready,
        message: active
            ? 'Welcome to Premium! Ads are gone.'
            : pending
                ? 'Payment pending. Premium starts once Google confirms it.'
                : 'This subscription has ended.',
      ));
    } on FirebaseFunctionsException catch (error) {
      if (quiet) return;
      // Not completed: Google Play hands the purchase back on the next start,
      // so a network problem never loses a payment.
      _set(state.copyWith(
        phase: PremiumPhase.ready,
        message: error.code == 'permission-denied'
            ? (error.message ?? 'This purchase belongs to another account.')
            : error.code == 'failed-precondition' || error.code == 'resource-exhausted'
                ? (error.message ?? 'Please try again.')
                : 'Payment received. We will activate Premium as soon as we reach the server.',
      ));
    } catch (_) {
      if (quiet) return;
      _set(state.copyWith(
        phase: PremiumPhase.ready,
        message: 'Payment received. We will activate Premium as soon as we reach the server.',
      ));
    }
  }

  void clearMessage() => _set(state.copyWith(clearMessage: true));

  void _set(PremiumState next) {
    if (mounted) state = next;
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}

/// Kept alive for the whole app run so purchases finished in the background
/// are always handled.
final premiumControllerProvider = StateNotifierProvider<PremiumController, PremiumState>((ref) {
  final controller = PremiumController(
    store: PlayPremiumStore(),
    verifier: FirebasePremiumVerifier(),
    currentUid: () {
      final user = ref.read(authProvider);
      return user == null || user.isGuest ? null : user.uid;
    },
    isPremium: () => ref.read(authProvider)?.isPremium ?? false,
  );
  unawaited(controller.start());
  return controller;
});

/// Google Play's page for managing (or cancelling) the subscription.
Uri get managePremiumUri => Uri.parse(
    'https://play.google.com/store/account/subscriptions?sku=$premiumSubscriptionId&package=$premiumPackageName');
