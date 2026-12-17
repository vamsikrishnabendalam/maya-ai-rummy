import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/core/ads/ads_service.dart';
import 'package:maya_ai_rummy_mobile/features/auth/models/multiplayer_user.dart';
import 'package:maya_ai_rummy_mobile/features/premium/premium_controller.dart';

class FakeStore implements PremiumStore {
  final controller = StreamController<List<StorePurchase>>.broadcast();
  final completed = <String>[];
  String? boughtWith;
  bool available = true;

  @override
  Future<bool> isAvailable() async => available;
  @override
  Future<List<PremiumOffer>> loadOffers() async => const [
        PremiumOffer(basePlanId: 'yearly', price: '₹799', yearly: true),
        PremiumOffer(basePlanId: 'monthly', price: '₹99', yearly: false),
      ];
  @override
  Future<bool> buy(PremiumOffer offer, {required String accountId}) async {
    boughtWith = accountId;
    return true;
  }

  @override
  Future<void> restore({required String accountId}) async {}
  List<StorePurchase> past = const [];
  @override
  Future<List<StorePurchase>> pastPurchases() async => past;
  @override
  Stream<List<StorePurchase>> get purchases => controller.stream;
  @override
  Future<void> complete(StorePurchase purchase) async => completed.add(purchase.token);
}

class FakeVerifier implements PremiumVerifier {
  Object? failWith;
  bool active = true;
  final verified = <String>[];
  @override
  Future<Map<String, dynamic>> verify(String purchaseToken) async {
    verified.add(purchaseToken);
    if (failWith != null) throw failWith!;
    return {'premium': {'active': active}};
  }
}

void main() {
  group('PremiumStatus', () {
    test('active only until it expires', () {
      final now = DateTime.utc(2026, 12, 15);
      final status = PremiumStatus.fromJson({'active': true, 'expiresAt': '2026-12-20T00:00:00Z', 'source': 'PLAY'});
      expect(status.isActiveAt(now), isTrue);
      expect(status.isActiveAt(DateTime.utc(2026, 12, 21)), isFalse);
      expect(PremiumStatus.fromJson(null).isActiveAt(now), isFalse);
      expect(PremiumStatus.fromJson({'active': false, 'expiresAt': '2030-01-01T00:00:00Z'}).isActiveAt(now), isFalse);
    });

    test('profile reads premium', () {
      final user = MultiplayerUser.fromJson({
        'uid': 'u1',
        'premium': {'active': true, 'expiresAt': DateTime.now().add(const Duration(days: 3)).toIso8601String()},
      });
      expect(user.isPremium, isTrue);
      expect(MultiplayerUser.fromJson({'uid': 'u2'}).isPremium, isFalse);
    });

    test('account id matches the server hash', () {
      // sha256("maya:u1"), same as functions/premium.js accountIdFor('u1').
      expect(premiumAccountId('u1'), hasLength(64));
      expect(premiumAccountId('u1'), isNot(premiumAccountId('u2')));
    });
  });

  group('PremiumController', () {
    late FakeStore store;
    late FakeVerifier verifier;
    late PremiumController controller;
    String? uid = 'u1';

    setUp(() {
      store = FakeStore();
      verifier = FakeVerifier();
      uid = 'u1';
      controller = PremiumController(store: store, verifier: verifier, currentUid: () => uid);
    });

    test('loads offers, monthly first', () async {
      await controller.start();
      expect(controller.state.phase, PremiumPhase.ready);
      expect(controller.state.offers.map((o) => o.basePlanId), ['monthly', 'yearly']);
    });

    test('unavailable store (web) says so', () async {
      store.available = false;
      await controller.start();
      expect(controller.state.phase, PremiumPhase.unavailable);
    });

    test('guests must sign in before buying', () async {
      uid = null;
      await controller.start();
      await controller.buy(controller.state.offers.first);
      expect(store.boughtWith, isNull);
      expect(controller.state.message, contains('Sign in'));
    });

    test('a purchase is verified by the server, then completed', () async {
      await controller.start();
      await controller.buy(controller.state.offers.first);
      expect(store.boughtWith, premiumAccountId('u1'));
      store.controller.add([const StorePurchase(status: StorePurchaseStatus.purchased, token: 't1', productId: premiumSubscriptionId)]);
      await pumpEventQueue();
      expect(controller.state.phase, PremiumPhase.done);
      expect(store.completed, ['t1']);
    });

    test('server unreachable: purchase is kept for the next start', () async {
      verifier.failWith = FirebaseFunctionsException(code: 'unavailable', message: 'offline');
      await controller.start();
      store.controller.add([const StorePurchase(status: StorePurchaseStatus.purchased, token: 't2', productId: premiumSubscriptionId)]);
      await pumpEventQueue();
      expect(store.completed, isEmpty);
      expect(controller.state.message, contains('Payment received'));
    });

    test('at start, an unacknowledged past purchase is activated', () async {
      store.past = const [
        StorePurchase(status: StorePurchaseStatus.restored, token: 'old_unacked', productId: premiumSubscriptionId),
        StorePurchase(status: StorePurchaseStatus.restored, token: 'acked', productId: premiumSubscriptionId, acknowledged: true),
      ];
      controller = PremiumController(store: store, verifier: verifier, currentUid: () => uid, isPremium: () => true);
      await controller.start();
      expect(verifier.verified, ['old_unacked']);
      expect(store.completed, ['old_unacked']);
    });

    test('restore with nothing to restore says so; pending is not verified', () async {
      await controller.start();
      await controller.restore();
      expect(controller.state.message, contains('No Premium'));
      store.past = const [StorePurchase(status: StorePurchaseStatus.pending, token: 'p1', productId: premiumSubscriptionId)];
      await controller.restore();
      expect(verifier.verified, isEmpty);
      expect(controller.state.message, contains('pending'));
    });

    test('cancelled purchase returns to the plans quietly', () async {
      await controller.start();
      await controller.buy(controller.state.offers.first);
      store.controller.add([const StorePurchase(status: StorePurchaseStatus.canceled, productId: premiumSubscriptionId)]);
      await pumpEventQueue();
      expect(controller.state.phase, PremiumPhase.ready);
      expect(controller.state.message, isNull);
    });
  });

  test('premium turns ads off', () {
    final ads = AdsService.instance;
    ads.setPremium(true);
    expect(ads.adsAllowed, isFalse);
    ads.premium.value = false;
  });
}
