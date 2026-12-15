import 'package:flutter/foundation.dart';

import '../../../core/ads/ads_service.dart';
import 'rewarded_web_stub.dart' if (dart.library.js_interop) 'rewarded_web.dart' as web;

/// How a rewarded video ended.
enum RewardedOutcome {
  /// The player watched it to the end and earned the reward.
  earned,

  /// The player closed it early.
  dismissed,

  /// No video could be shown (none in stock, ads blocked, not set up yet).
  unavailable,
}

/// Shows one rewarded video. [sessionId] goes to AdMob as the reward's
/// custom data, so its server-side callback can credit the right reward.
abstract class RewardedAdPlayer {
  Future<RewardedOutcome> show({required String uid, required String sessionId});

  /// What the server should be told the ad ran on.
  String get platform;
}

class _MobilePlayer implements RewardedAdPlayer {
  @override
  String get platform => defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android';

  @override
  Future<RewardedOutcome> show({required String uid, required String sessionId}) =>
      AdsService.instance.showRewarded(uid: uid, sessionId: sessionId);
}

class _WebPlayer implements RewardedAdPlayer {
  @override
  String get platform => 'web';

  @override
  Future<RewardedOutcome> show({required String uid, required String sessionId}) async {
    switch (await web.showWebRewardedAd()) {
      case 'viewed':
        return RewardedOutcome.earned;
      case 'dismissed':
        return RewardedOutcome.dismissed;
      default:
        return RewardedOutcome.unavailable;
    }
  }
}

class _NoAdsPlayer implements RewardedAdPlayer {
  @override
  String get platform => 'web';

  @override
  Future<RewardedOutcome> show({required String uid, required String sessionId}) async => RewardedOutcome.unavailable;
}

RewardedAdPlayer defaultRewardedAdPlayer() {
  if (kIsWeb) return _WebPlayer();
  if (AdsService.supported) return _MobilePlayer();
  return _NoAdsPlayer();
}
