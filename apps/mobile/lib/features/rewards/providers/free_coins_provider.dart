import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/firebase_config.dart';
import '../../auth/providers/auth_provider.dart';
import '../ads/rewarded_ad_player.dart';

enum FreeCoinsPhase {
  /// Ready, or waiting for the cooldown / tomorrow.
  idle,

  /// Asking the server for a reward session and loading the video.
  starting,

  /// The video is on screen.
  watching,

  /// Video done; waiting for the server to credit the coins.
  claiming,

  /// Coins credited; [FreeCoinsState.lastReward] says how many.
  granted,
}

class FreeCoinsState {
  const FreeCoinsState({
    this.phase = FreeCoinsPhase.idle,
    this.coinsPerVideo = 100,
    this.dailyLimit = 5,
    this.remaining,
    this.nextAt,
    this.refusal,
    this.message,
    this.lastReward,
  });

  final FreeCoinsPhase phase;
  final int coinsPerVideo;
  final int dailyLimit;

  /// Videos left today; null until the server has answered.
  final int? remaining;

  /// When the cooldown ends, if one is running.
  final DateTime? nextAt;

  /// Why no video can be watched now (signed out, limit reached…).
  final String? refusal;

  /// One-off note for the player (no video available, closed early…).
  final String? message;

  /// Coins credited by the last video.
  final int? lastReward;

  bool get busy => phase == FreeCoinsPhase.starting || phase == FreeCoinsPhase.watching || phase == FreeCoinsPhase.claiming;

  bool canWatch(DateTime now) =>
      !busy && refusal == null && (remaining ?? 1) > 0 && (nextAt == null || !now.isBefore(nextAt!));

  FreeCoinsState copyWith({
    FreeCoinsPhase? phase,
    int? coinsPerVideo,
    int? dailyLimit,
    int? remaining,
    DateTime? nextAt,
    bool clearNextAt = false,
    String? refusal,
    bool clearRefusal = false,
    String? message,
    bool clearMessage = false,
    int? lastReward,
  }) =>
      FreeCoinsState(
        phase: phase ?? this.phase,
        coinsPerVideo: coinsPerVideo ?? this.coinsPerVideo,
        dailyLimit: dailyLimit ?? this.dailyLimit,
        remaining: remaining ?? this.remaining,
        nextAt: clearNextAt ? null : (nextAt ?? this.nextAt),
        refusal: clearRefusal ? null : (refusal ?? this.refusal),
        message: clearMessage ? null : (message ?? this.message),
        lastReward: lastReward ?? this.lastReward,
      );
}

/// The server calls behind free coins (see functions/adRewards.js).
abstract class AdRewardApi {
  Future<Map<String, dynamic>> status();
  Future<Map<String, dynamic>> start(String platform);
  Future<Map<String, dynamic>> confirm(String sessionId);
}

class FirebaseAdRewardApi implements AdRewardApi {
  Future<Map<String, dynamic>> _call(String name, [Map<String, dynamic>? data]) async {
    if (!FirebaseConfig.isInitialized) {
      throw FirebaseFunctionsException(code: 'unavailable', message: 'Free coins need an internet connection.');
    }
    final reply = await FirebaseFunctions.instance
        .httpsCallable(name, options: HttpsCallableOptions(timeout: const Duration(seconds: 25)))
        .call<Map<String, dynamic>>(data);
    return Map<String, dynamic>.from(reply.data);
  }

  @override
  Future<Map<String, dynamic>> status() => _call('getAdRewardStatus');

  @override
  Future<Map<String, dynamic>> start(String platform) => _call('startAdReward', {'platform': platform});

  @override
  Future<Map<String, dynamic>> confirm(String sessionId) => _call('confirmAdReward', {'sessionId': sessionId});
}

class FreeCoinsController extends StateNotifier<FreeCoinsState> {
  FreeCoinsController({
    required AdRewardApi api,
    required RewardedAdPlayer player,
    required String? Function() currentUid,
    DateTime Function()? clock,
    Duration pendingPoll = const Duration(seconds: 2),
    Duration earlyRetry = const Duration(seconds: 6),
    int pendingTries = 10,
  })  : _api = api,
        _player = player,
        _currentUid = currentUid,
        _clock = clock ?? DateTime.now,
        _pendingPoll = pendingPoll,
        _earlyRetry = earlyRetry,
        _pendingTries = pendingTries,
        super(const FreeCoinsState());

  final AdRewardApi _api;
  final RewardedAdPlayer _player;
  final String? Function() _currentUid;
  final DateTime Function() _clock;
  final Duration _pendingPoll;
  final Duration _earlyRetry;
  final int _pendingTries;

  /// Loads today's numbers from the server.
  Future<void> refresh() async {
    if (_currentUid() == null) {
      _set(state.copyWith(refusal: 'Sign in to earn free coins.', remaining: 0));
      return;
    }
    try {
      _apply(await _api.status());
    } catch (_) {
      // Keep what we had; the button still works and the server re-checks.
    }
  }

  void _apply(Map<String, dynamic> status) {
    final waitMs = (status['waitMs'] as num?)?.toInt();
    final refusal = status['refusal'] as String?;
    _set(state.copyWith(
      coinsPerVideo: (status['coins'] as num?)?.toInt(),
      dailyLimit: (status['dailyLimit'] as num?)?.toInt(),
      remaining: (status['remaining'] as num?)?.toInt(),
      nextAt: waitMs != null && waitMs > 0 ? _clock().add(Duration(milliseconds: waitMs)) : null,
      clearNextAt: waitMs == null || waitMs <= 0,
      // A cooldown is shown as a countdown, not as a refusal.
      refusal: waitMs != null && waitMs > 0 ? null : refusal,
      clearRefusal: refusal == null || (waitMs != null && waitMs > 0),
    ));
  }

  /// Watches one video and collects its coins.
  Future<void> watchVideo() async {
    final uid = _currentUid();
    if (uid == null || !state.canWatch(_clock())) return;
    _set(state.copyWith(phase: FreeCoinsPhase.starting, clearMessage: true));
    String sessionId;
    try {
      final start = await _api.start(_player.platform);
      sessionId = start['sessionId'] as String;
    } on FirebaseFunctionsException catch (error) {
      _set(state.copyWith(phase: FreeCoinsPhase.idle, message: error.message ?? 'Free coins are unavailable right now.'));
      unawaited(refresh());
      return;
    } catch (_) {
      _set(state.copyWith(phase: FreeCoinsPhase.idle, message: 'Free coins are unavailable right now. Check your connection.'));
      return;
    }

    _set(state.copyWith(phase: FreeCoinsPhase.watching));
    final outcome = await _player.show(uid: uid, sessionId: sessionId);
    if (outcome == RewardedOutcome.unavailable) {
      _set(state.copyWith(phase: FreeCoinsPhase.idle, message: 'No video is available right now. Please try again in a little while.'));
      return;
    }
    if (outcome == RewardedOutcome.dismissed) {
      _set(state.copyWith(phase: FreeCoinsPhase.idle, message: 'Watch the whole video to get your coins.'));
      return;
    }

    _set(state.copyWith(phase: FreeCoinsPhase.claiming));
    var retriedEarly = false;
    for (var attempt = 0; attempt < _pendingTries; attempt++) {
      try {
        final reply = await _api.confirm(sessionId);
        if (reply['status'] == 'GRANTED') {
          final remaining = (reply['remaining'] as num?)?.toInt();
          _set(state.copyWith(
            phase: FreeCoinsPhase.granted,
            lastReward: (reply['coins'] as num?)?.toInt() ?? state.coinsPerVideo,
            remaining: remaining,
          ));
          unawaited(refresh());
          return;
        }
        // AdMob's server callback hasn't arrived yet.
        await Future<void>.delayed(_pendingPoll);
      } on FirebaseFunctionsException catch (error) {
        if (error.code == 'unavailable' || error.code == 'deadline-exceeded') {
          await Future<void>.delayed(_pendingPoll);
          continue;
        }
        // A very short video can finish before the server's minimum watch
        // time; one later try is then accepted.
        if (error.code == 'failed-precondition' && !retriedEarly && (error.message ?? '').contains('whole video')) {
          retriedEarly = true;
          await Future<void>.delayed(_earlyRetry);
          continue;
        }
        _set(state.copyWith(phase: FreeCoinsPhase.idle, message: error.message ?? 'Could not add your coins.'));
        unawaited(refresh());
        return;
      } catch (_) {
        await Future<void>.delayed(_pendingPoll);
      }
    }
    _set(state.copyWith(
      phase: FreeCoinsPhase.idle,
      message: 'Your coins are on their way. They will appear in your balance shortly.',
    ));
    unawaited(refresh());
  }

  /// Back to idle after the success animation.
  void acknowledge() {
    if (state.phase == FreeCoinsPhase.granted) _set(state.copyWith(phase: FreeCoinsPhase.idle));
  }

  void clearMessage() => _set(state.copyWith(clearMessage: true));

  void _set(FreeCoinsState next) {
    if (mounted) state = next;
  }
}

final freeCoinsProvider = StateNotifierProvider.autoDispose<FreeCoinsController, FreeCoinsState>((ref) {
  final controller = FreeCoinsController(
    api: FirebaseAdRewardApi(),
    player: defaultRewardedAdPlayer(),
    currentUid: () {
      final user = ref.read(authProvider);
      return user == null || user.isGuest ? null : user.uid;
    },
  );
  unawaited(controller.refresh());
  return controller;
});
