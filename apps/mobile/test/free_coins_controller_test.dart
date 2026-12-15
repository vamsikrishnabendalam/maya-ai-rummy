import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/rewards/ads/rewarded_ad_player.dart';
import 'package:maya_ai_rummy_mobile/features/rewards/providers/free_coins_provider.dart';

class FakeApi implements AdRewardApi {
  Map<String, dynamic> statusReply = {'coins': 100, 'dailyLimit': 5, 'remaining': 5, 'refusal': null};
  Object? startError;
  final List<Map<String, dynamic>> confirmReplies = [];
  int confirms = 0;

  @override
  Future<Map<String, dynamic>> status() async => statusReply;

  @override
  Future<Map<String, dynamic>> start(String platform) async {
    if (startError != null) throw startError!;
    return {'sessionId': 'a' * 32, 'coins': 100, 'remaining': 5};
  }

  @override
  Future<Map<String, dynamic>> confirm(String sessionId) async {
    confirms++;
    return confirmReplies.isEmpty ? {'status': 'PENDING'} : confirmReplies.removeAt(0);
  }
}

class FakePlayer implements RewardedAdPlayer {
  FakePlayer(this.outcome);
  RewardedOutcome outcome;
  int shows = 0;

  @override
  String get platform => 'web';

  @override
  Future<RewardedOutcome> show({required String uid, required String sessionId}) async {
    shows++;
    return outcome;
  }
}

void main() {
  FreeCoinsController make(FakeApi api, FakePlayer player, {String? uid = 'u1'}) => FreeCoinsController(
        api: api,
        player: player,
        currentUid: () => uid,
        pendingPoll: Duration.zero,
        pendingTries: 3,
      );

  test('watching a whole video credits the coins', () async {
    final api = FakeApi()..confirmReplies.add({'status': 'GRANTED', 'coins': 100, 'remaining': 4, 'newBalance': 600});
    final c = make(api, FakePlayer(RewardedOutcome.earned));
    await c.refresh();
    await c.watchVideo();
    expect(c.state.phase, FreeCoinsPhase.granted);
    expect(c.state.lastReward, 100);
    c.acknowledge();
    expect(c.state.phase, FreeCoinsPhase.idle);
  });

  test('closing early or no video gives a message and no claim', () async {
    final api = FakeApi();
    final c = make(api, FakePlayer(RewardedOutcome.dismissed));
    await c.watchVideo();
    expect(c.state.message, contains('whole video'));
    final d = make(api, FakePlayer(RewardedOutcome.unavailable));
    await d.watchVideo();
    expect(d.state.message, contains('No video'));
    expect(api.confirms, 0);
  });

  test('waits for the AdMob callback, then gives up politely', () async {
    final api = FakeApi();
    final c = make(api, FakePlayer(RewardedOutcome.earned));
    await c.watchVideo();
    expect(api.confirms, 3);
    expect(c.state.phase, FreeCoinsPhase.idle);
    expect(c.state.message, contains('on their way'));
  });

  test('server refusals are shown and the daily limit disables the button', () async {
    final api = FakeApi()
      ..startError = FirebaseFunctionsException(code: 'resource-exhausted', message: 'Come back tomorrow!')
      ..statusReply = {'coins': 100, 'dailyLimit': 5, 'remaining': 0, 'refusal': 'Come back tomorrow!'};
    final player = FakePlayer(RewardedOutcome.earned);
    final c = make(api, player);
    await c.refresh();
    expect(c.state.canWatch(DateTime.now()), isFalse);
    await c.watchVideo();
    expect(player.shows, 0);
  });

  test('a cooldown shows as a countdown, not a refusal', () async {
    final api = FakeApi()..statusReply = {'remaining': 3, 'waitMs': 20000, 'refusal': 'Next reward video in 20 s.'};
    final c = make(api, FakePlayer(RewardedOutcome.earned));
    await c.refresh();
    expect(c.state.refusal, isNull);
    expect(c.state.nextAt, isNotNull);
    expect(c.state.canWatch(DateTime.now()), isFalse);
  });

  test('signed-out players are asked to sign in', () async {
    final c = make(FakeApi(), FakePlayer(RewardedOutcome.earned), uid: null);
    await c.refresh();
    expect(c.state.refusal, contains('Sign in'));
  });
}
