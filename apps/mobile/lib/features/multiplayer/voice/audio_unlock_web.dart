import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Plays the audio elements LiveKit adds for other players' voices.
/// Browsers block these until the player taps the page, so this is called
/// from taps. Returns false while any of them is still blocked.
Future<bool> playVoiceAudio() async {
  var allPlaying = true;
  try {
    final document = globalContext['document'] as JSObject;
    final list = document.callMethod<JSObject>('querySelectorAll'.toJS, '#livekit_audio_container audio'.toJS);
    final count = (list['length'] as JSNumber).toDartInt;
    for (var i = 0; i < count; i++) {
      final element = list.callMethod<JSObject>('item'.toJS, i.toJS);
      try {
        await element.callMethod<JSPromise<JSAny?>>('play'.toJS).toDart;
      } catch (_) {
        allPlaying = false;
      }
    }
  } catch (_) {
    return false;
  }
  return allPlaying;
}
