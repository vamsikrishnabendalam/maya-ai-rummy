import 'dart:async';

import 'package:livekit_client/livekit_client.dart';

import 'audio_unlock_stub.dart' if (dart.library.js_interop) 'audio_unlock_web.dart';
import 'voice_chat_controller.dart';

/// [VoiceBackend] on LiveKit, audio only.
class LiveKitVoiceBackend implements VoiceBackend {
  LiveKitVoiceBackend();

  final _events = StreamController<VoiceEvent>.broadcast();
  final Set<String> _muted = {};
  Room? _room;
  EventsListener<RoomEvent>? _listener;

  @override
  Stream<VoiceEvent> get events => _events.stream;

  @override
  Future<void> connect(String url, String token) async {
    final room = Room(
      roomOptions: const RoomOptions(
        adaptiveStream: false,
        dynacast: false,
        defaultAudioCaptureOptions: AudioCaptureOptions(
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
        ),
      ),
    );
    _room = room;
    final listener = room.createListener();
    _listener = listener;
    listener
      ..on<ActiveSpeakersChangedEvent>((event) {
        _emit(VoiceSpeakers({for (final p in event.speakers) p.identity}));
      })
      ..on<ParticipantConnectedEvent>((_) => _emitPeers())
      ..on<ParticipantDisconnectedEvent>((_) => _emitPeers())
      ..on<TrackSubscribedEvent>((event) {
        if (_muted.contains(event.participant.identity)) {
          unawaited(event.publication.disable());
        }
      })
      ..on<AudioPlaybackStatusChanged>((event) {
        _emit(VoicePlayback(playing: event.isPlaying));
      })
      ..on<RoomReconnectingEvent>((_) => _emit(const VoiceReconnecting()))
      ..on<RoomReconnectedEvent>((_) => _emit(const VoiceReconnected()))
      ..on<RoomDisconnectedEvent>((event) {
        // A disconnect we asked for is not news.
        if (event.reason != DisconnectReason.clientInitiated) {
          _emit(const VoiceDisconnected());
        }
      });
    await room.connect(url, token);
    await room.localParticipant?.setMicrophoneEnabled(false);
    _emitPeers();
    // The join tap is recent enough that browsers usually allow playback now.
    await startPlayback();
  }

  @override
  Future<void> startPlayback() async {
    if (_room == null) return;
    // Not room.startAudio(): on the web it also checks an AudioContext the
    // library opens before any tap, which stays suspended and reads as a
    // failure even when voices are playing.
    _emit(VoicePlayback(playing: await playVoiceAudio()));
  }

  @override
  Future<void> setMicEnabled(bool enabled) async {
    await _room?.localParticipant?.setMicrophoneEnabled(enabled);
  }

  @override
  Future<void> setPeerMuted(String uid, bool muted) async {
    muted ? _muted.add(uid) : _muted.remove(uid);
    final peer = _room?.remoteParticipants[uid];
    if (peer == null) return;
    for (final publication in peer.audioTrackPublications) {
      muted ? await publication.disable() : await publication.enable();
    }
  }

  @override
  Future<void> disconnect() async {
    final room = _room;
    _room = null;
    await _listener?.dispose();
    _listener = null;
    if (room != null) {
      await room.disconnect();
      await room.dispose();
    }
    await _events.close();
  }

  void _emitPeers() {
    final room = _room;
    if (room == null) return;
    _emit(VoicePeers(room.remoteParticipants.keys.toSet()));
  }

  void _emit(VoiceEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}
