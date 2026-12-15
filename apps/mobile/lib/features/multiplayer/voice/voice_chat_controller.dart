import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/firebase_config.dart';
import 'livekit_voice_backend.dart';

/// Voice chat at a multiplayer table (voice only).
///
/// Everyone joins muted and unmutes with the mic button. Each player can
/// silence any other player for themselves only. Leaving the table screen
/// leaves the call.

enum VoiceStatus { off, connecting, connected, reconnecting, error }

@immutable
class VoiceChatState {
  const VoiceChatState({
    this.status = VoiceStatus.off,
    this.micOn = false,
    this.speaking = const {},
    this.inCall = const {},
    this.mutedByMe = const {},
    this.message,
    this.soundBlocked = false,
  });

  final VoiceStatus status;
  final bool micOn;

  /// Players (uids) talking right now, including this player.
  final Set<String> speaking;

  /// Other players (uids) currently in the call.
  final Set<String> inCall;

  /// Players this player has silenced for themselves.
  final Set<String> mutedByMe;

  /// Last problem to show the player, if any.
  final String? message;

  /// The browser refused to play other players' voices until the player
  /// taps the page; [VoiceChatController.unlockSound] fixes it.
  final bool soundBlocked;

  bool get isLive => status == VoiceStatus.connected || status == VoiceStatus.reconnecting;

  VoiceChatState copyWith({
    VoiceStatus? status,
    bool? micOn,
    Set<String>? speaking,
    Set<String>? inCall,
    Set<String>? mutedByMe,
    String? message,
    bool clearMessage = false,
    bool? soundBlocked,
  }) =>
      VoiceChatState(
        status: status ?? this.status,
        micOn: micOn ?? this.micOn,
        speaking: speaking ?? this.speaking,
        inCall: inCall ?? this.inCall,
        mutedByMe: mutedByMe ?? this.mutedByMe,
        message: clearMessage ? null : (message ?? this.message),
        soundBlocked: soundBlocked ?? this.soundBlocked,
      );
}

/// What the call backend reports. The LiveKit implementation is in
/// [LiveKitVoiceBackend]; tests use a fake.
sealed class VoiceEvent {
  const VoiceEvent();
}

class VoiceSpeakers extends VoiceEvent {
  const VoiceSpeakers(this.uids);
  final Set<String> uids;
}

class VoicePeers extends VoiceEvent {
  const VoicePeers(this.uids);
  final Set<String> uids;
}

class VoiceReconnecting extends VoiceEvent {
  const VoiceReconnecting();
}

class VoiceReconnected extends VoiceEvent {
  const VoiceReconnected();
}

class VoiceDisconnected extends VoiceEvent {
  const VoiceDisconnected();
}

/// Whether other players' audio is actually playing on this device.
class VoicePlayback extends VoiceEvent {
  const VoicePlayback({required this.playing});
  final bool playing;
}

abstract class VoiceBackend {
  Stream<VoiceEvent> get events;
  Future<void> connect(String url, String token);
  Future<void> setMicEnabled(bool enabled);

  /// Stops (or resumes) receiving [uid]'s audio, also for audio they
  /// publish later.
  Future<void> setPeerMuted(String uid, bool muted);

  /// Starts playing other players' audio. Browsers allow this only during a
  /// tap, so call it from tap handlers.
  Future<void> startPlayback();
  Future<void> disconnect();
}

typedef VoicePass = ({String url, String token});
typedef VoicePassFetcher = Future<VoicePass> Function(String tableId);

Future<VoicePass> fetchVoicePass(String tableId) async {
  if (!FirebaseConfig.isInitialized) {
    throw const VoiceUnavailable('Voice chat needs an internet connection.');
  }
  final reply = await FirebaseFunctions.instance
      .httpsCallable('getVoiceToken', options: HttpsCallableOptions(timeout: const Duration(seconds: 25)))
      .call<Map<String, dynamic>>({'tableId': tableId});
  return (url: reply.data['url'] as String, token: reply.data['token'] as String);
}

class VoiceUnavailable implements Exception {
  const VoiceUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

class VoiceChatController extends StateNotifier<VoiceChatState> {
  VoiceChatController({
    required VoiceBackend Function() backendFactory,
    required VoicePassFetcher fetchPass,
  })  : _backendFactory = backendFactory,
        _fetchPass = fetchPass,
        super(const VoiceChatState());

  final VoiceBackend Function() _backendFactory;
  final VoicePassFetcher _fetchPass;
  VoiceBackend? _backend;
  StreamSubscription<VoiceEvent>? _events;
  String? _tableId;

  // Bumped by every join and leave; a slow join that finishes after a leave
  // (or a newer join) sees a stale value and backs out.
  int _generation = 0;
  Future<void> _micChange = Future.value();

  String? get tableId => _tableId;

  /// Joins [tableId]'s call muted. Joining the call already joined is a no-op.
  Future<void> join(String tableId) async {
    if (_tableId == tableId && state.status != VoiceStatus.off && state.status != VoiceStatus.error) {
      return;
    }
    await leave();
    final generation = ++_generation;
    _tableId = tableId;
    _set(state.copyWith(status: VoiceStatus.connecting, micOn: false, clearMessage: true));
    final backend = _backendFactory();
    try {
      final pass = await _fetchPass(tableId);
      if (generation != _generation) return;
      _backend = backend;
      _events = backend.events.listen(_onEvent);
      await backend.connect(pass.url, pass.token);
      if (generation != _generation) {
        await backend.disconnect();
        return;
      }
      for (final uid in state.mutedByMe) {
        await backend.setPeerMuted(uid, true);
      }
      _set(state.copyWith(status: VoiceStatus.connected));
    } catch (error) {
      if (generation != _generation) return;
      await _teardown();
      _set(VoiceChatState(
        status: VoiceStatus.error,
        mutedByMe: state.mutedByMe,
        message: _friendly(error),
      ));
    }
  }

  /// Turns this player's microphone on or off. Taps are applied in order,
  /// and only while connected.
  Future<void> toggleMic() {
    _micChange = _micChange.then((_) async {
      final backend = _backend;
      if (backend == null || state.status != VoiceStatus.connected) return;
      final next = !state.micOn;
      await unlockSound();
      try {
        await backend.setMicEnabled(next);
        _set(state.copyWith(micOn: next, clearMessage: true));
      } catch (error) {
        _set(state.copyWith(
          micOn: false,
          message: next ? 'Allow microphone access to talk. You can still listen.' : _friendly(error),
        ));
      }
    });
    return _micChange;
  }

  /// Retries playing other players' voices; call from a tap.
  Future<void> unlockSound() async {
    final backend = _backend;
    if (backend == null) return;
    try {
      await backend.startPlayback();
    } catch (_) {
      // Still blocked; the button keeps offering the tap.
    }
  }

  /// Silences (or un-silences) [uid] for this player only.
  Future<void> toggleMuteFor(String uid) async {
    final muted = !state.mutedByMe.contains(uid);
    final next = {...state.mutedByMe};
    muted ? next.add(uid) : next.remove(uid);
    _set(state.copyWith(mutedByMe: next));
    try {
      await _backend?.setPeerMuted(uid, muted);
    } catch (_) {
      // Applied again on the next join; nothing else to do here.
    }
  }

  Future<void> leave() async {
    _generation++;
    _tableId = null;
    await _teardown();
    _set(VoiceChatState(mutedByMe: state.mutedByMe));
  }

  Future<void> _teardown() async {
    final backend = _backend;
    _backend = null;
    await _events?.cancel();
    _events = null;
    if (backend != null) {
      try {
        await backend.disconnect();
      } catch (_) {}
    }
  }

  void _onEvent(VoiceEvent event) {
    switch (event) {
      case VoiceSpeakers(:final uids):
        _set(state.copyWith(speaking: uids));
      case VoicePeers(:final uids):
        _set(state.copyWith(inCall: uids));
      case VoiceReconnecting():
        _set(state.copyWith(status: VoiceStatus.reconnecting));
      case VoiceReconnected():
        _set(state.copyWith(status: VoiceStatus.connected));
      case VoicePlayback(:final playing):
        _set(state.copyWith(soundBlocked: !playing));
      case VoiceDisconnected():
        _generation++;
        _tableId = null;
        unawaited(_teardown());
        _set(VoiceChatState(
          status: VoiceStatus.error,
          mutedByMe: state.mutedByMe,
          message: 'Voice chat disconnected. Tap the mic to rejoin.',
        ));
    }
  }

  void _set(VoiceChatState next) {
    if (mounted) state = next;
  }

  static String _friendly(Object error) {
    if (error is VoiceUnavailable) return error.message;
    if (error is FirebaseFunctionsException) {
      return error.message ?? 'Voice chat is unavailable right now.';
    }
    return 'Could not connect to voice chat. Check your connection and try again.';
  }

  @override
  void dispose() {
    _generation++;
    unawaited(_teardown());
    super.dispose();
  }
}

final voiceChatProvider =
    StateNotifierProvider.autoDispose<VoiceChatController, VoiceChatState>((ref) {
  return VoiceChatController(
    backendFactory: LiveKitVoiceBackend.new,
    fetchPass: fetchVoicePass,
  );
});
