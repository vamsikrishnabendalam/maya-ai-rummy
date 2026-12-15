import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/voice/voice_chat_controller.dart';

class FakeBackend implements VoiceBackend {
  final events$ = StreamController<VoiceEvent>.broadcast();
  Completer<void>? connectGate;
  bool micFails = false;
  bool? mic;
  final Map<String, bool> peerMuted = {};
  int connects = 0;
  int disconnects = 0;

  @override
  Stream<VoiceEvent> get events => events$.stream;

  @override
  Future<void> connect(String url, String token) async {
    connects++;
    if (connectGate != null) await connectGate!.future;
  }

  @override
  Future<void> setMicEnabled(bool enabled) async {
    if (micFails && enabled) throw Exception('NotAllowedError');
    mic = enabled;
  }

  @override
  Future<void> setPeerMuted(String uid, bool muted) async => peerMuted[uid] = muted;

  int playbackStarts = 0;

  @override
  Future<void> startPlayback() async => playbackStarts++;

  @override
  Future<void> disconnect() async => disconnects++;
}

void main() {
  late List<FakeBackend> backends;
  late List<String> passRequests;
  Object? passError;

  VoiceChatController make({FakeBackend Function()? backend}) {
    return VoiceChatController(
      backendFactory: () {
        final b = backend?.call() ?? FakeBackend();
        backends.add(b);
        return b;
      },
      fetchPass: (tableId) async {
        passRequests.add(tableId);
        if (passError != null) throw passError!;
        return (url: 'wss://voice.test', token: 'tok-$tableId');
      },
    );
  }

  setUp(() {
    backends = [];
    passRequests = [];
    passError = null;
  });

  test('joins muted, then the mic toggles on and off', () async {
    final c = make();
    await c.join('T1');
    expect(c.state.status, VoiceStatus.connected);
    expect(c.state.micOn, isFalse);
    await c.toggleMic();
    expect(c.state.micOn, isTrue);
    expect(backends.single.mic, isTrue);
    await c.toggleMic();
    expect(c.state.micOn, isFalse);
  });

  test('joining the same table twice connects once', () async {
    final c = make();
    await Future.wait([c.join('T1'), c.join('T1')]);
    await c.join('T1');
    expect(c.state.status, VoiceStatus.connected);
    expect(backends.where((b) => b.connects > 0 && b.disconnects == 0).length, 1);
  });

  test('leaving while still connecting never ends up connected', () async {
    final gate = Completer<void>();
    final c = make(backend: () => FakeBackend()..connectGate = gate);
    final joining = c.join('T1');
    await Future<void>.delayed(Duration.zero);
    expect(c.state.status, VoiceStatus.connecting);
    await c.leave();
    gate.complete();
    await joining;
    expect(c.state.status, VoiceStatus.off);
    expect(backends.single.disconnects, greaterThan(0));
  });

  test('mic taps before the call is up are ignored', () async {
    final gate = Completer<void>();
    final c = make(backend: () => FakeBackend()..connectGate = gate);
    final joining = c.join('T1');
    await Future<void>.delayed(Duration.zero);
    await c.toggleMic();
    expect(c.state.micOn, isFalse);
    gate.complete();
    await joining;
    expect(c.state.micOn, isFalse);
  });

  test('rapid mic taps are applied in order', () async {
    final c = make();
    await c.join('T1');
    await Future.wait([c.toggleMic(), c.toggleMic(), c.toggleMic()]);
    expect(c.state.micOn, isTrue);
    expect(backends.single.mic, isTrue);
  });

  test('a refused microphone keeps the player listening, with a message', () async {
    final c = make(backend: () => FakeBackend()..micFails = true);
    await c.join('T1');
    await c.toggleMic();
    expect(c.state.status, VoiceStatus.connected);
    expect(c.state.micOn, isFalse);
    expect(c.state.message, contains('microphone'));
  });

  test('a refused pass shows the reason and connects nothing', () async {
    passError = const VoiceUnavailable('Only seated players can join the table voice chat.');
    final c = make();
    await c.join('T1');
    expect(c.state.status, VoiceStatus.error);
    expect(c.state.message, contains('seated'));
    expect(backends.single.connects, 0);
  });

  test('muting a player sticks across a rejoin', () async {
    final c = make();
    await c.join('T1');
    await c.toggleMuteFor('bob');
    expect(c.state.mutedByMe, contains('bob'));
    expect(backends.last.peerMuted['bob'], isTrue);
    await c.leave();
    await c.join('T1');
    expect(backends.last.peerMuted['bob'], isTrue);
    await c.toggleMuteFor('bob');
    expect(c.state.mutedByMe, isNot(contains('bob')));
    expect(backends.last.peerMuted['bob'], isFalse);
  });

  test('speakers, peers and a dropped call are reported', () async {
    final c = make();
    await c.join('T1');
    final b = backends.single;
    b.events$.add(const VoicePeers({'bob', 'cara'}));
    b.events$.add(const VoiceSpeakers({'bob'}));
    await Future<void>.delayed(Duration.zero);
    expect(c.state.inCall, {'bob', 'cara'});
    expect(c.state.speaking, {'bob'});
    b.events$.add(const VoiceReconnecting());
    await Future<void>.delayed(Duration.zero);
    expect(c.state.status, VoiceStatus.reconnecting);
    b.events$.add(const VoiceDisconnected());
    await Future<void>.delayed(Duration.zero);
    expect(c.state.status, VoiceStatus.error);
    expect(c.state.message, contains('rejoin'));
    expect(b.disconnects, greaterThan(0));
  });

  test('switching tables leaves the old call first', () async {
    final c = make();
    await c.join('T1');
    await c.join('T2');
    expect(passRequests, ['T1', 'T2']);
    expect(backends.first.disconnects, greaterThan(0));
    expect(c.state.status, VoiceStatus.connected);
  });

  test('disposing the controller hangs up', () async {
    final c = make();
    await c.join('T1');
    c.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(backends.single.disconnects, greaterThan(0));
  });

  test('blocked sound is reported and a tap retries playback', () async {
    final c = make();
    await c.join('T1');
    final b = backends.single;
    b.events$.add(const VoicePlayback(playing: false));
    await Future<void>.delayed(Duration.zero);
    expect(c.state.soundBlocked, isTrue);
    await c.unlockSound();
    expect(b.playbackStarts, 1);
    await c.toggleMic(); // a mic tap also retries playback
    expect(b.playbackStarts, 2);
    b.events$.add(const VoicePlayback(playing: true));
    await Future<void>.delayed(Duration.zero);
    expect(c.state.soundBlocked, isFalse);
  });
}
