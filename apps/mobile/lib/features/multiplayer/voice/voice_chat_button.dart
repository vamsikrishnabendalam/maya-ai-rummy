import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/table_models.dart';
import 'voice_chat_controller.dart';

const _gold = Color(0xFFF2CA50);
const _green = Color(0xFF34D399);
const _red = Color(0xFFF87171);

/// Mic control for the table voice chat.
///
/// Off: tap to join (listening, mic off). In the call: tap to turn the mic
/// on or off. The people button opens [VoiceChatPanel].
class VoiceChatButton extends ConsumerWidget {
  const VoiceChatButton({
    super.key,
    required this.tableId,
    required this.myUid,
    required this.players,
    this.compact = false,
  });

  final String tableId;
  final String myUid;
  final List<TablePlayer> players;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final voice = ref.watch(voiceChatProvider);
    final controller = ref.read(voiceChatProvider.notifier);

    ref.listen<VoiceChatState>(voiceChatProvider, (previous, next) {
      final message = next.message;
      if (message != null && message != previous?.message) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 3)));
      }
    });

    final size = compact ? 40.0 : 48.0;
    final iconSize = compact ? 20.0 : 24.0;
    final iSpeak = voice.micOn && voice.speaking.contains(myUid);

    late final IconData icon;
    late final Color color;
    late final String tooltip;
    VoidCallback? onTap;
    switch (voice.status) {
      case VoiceStatus.off:
      case VoiceStatus.error:
        icon = Icons.headset_mic_rounded;
        color = _gold;
        tooltip = 'Join voice chat';
        onTap = () => controller.join(tableId);
      case VoiceStatus.connecting:
        icon = Icons.headset_mic_rounded;
        color = _gold.withValues(alpha: 0.5);
        tooltip = 'Joining voice chat…';
      case VoiceStatus.connected:
      case VoiceStatus.reconnecting:
        icon = voice.micOn ? Icons.mic_rounded : Icons.mic_off_rounded;
        color = voice.micOn ? _green : _red;
        tooltip = voice.micOn ? 'Mute your mic' : 'Unmute your mic';
        onTap = voice.status == VoiceStatus.connected ? controller.toggleMic : null;
    }

    final mic = Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: InkResponse(
          onTap: onTap,
          radius: size / 2 + 4,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xEE140A22),
              border: Border.all(color: color, width: iSpeak ? 3 : 1.6),
              boxShadow: [
                BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 6, offset: const Offset(0, 2)),
                if (iSpeak) BoxShadow(color: _green.withValues(alpha: 0.6), blurRadius: 14, spreadRadius: 2),
              ],
            ),
            child: voice.status == VoiceStatus.connecting || voice.status == VoiceStatus.reconnecting
                ? Padding(
                    padding: EdgeInsets.all(size * 0.28),
                    child: const CircularProgressIndicator(strokeWidth: 2, color: _gold),
                  )
                : Icon(icon, color: color, size: iconSize),
          ),
        ),
      ),
    );

    if (!voice.isLive) return mic;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        mic,
        if (voice.soundBlocked) ...[
          const SizedBox(height: 6),
          Semantics(
            button: true,
            label: 'Tap to hear other players',
            child: InkResponse(
              onTap: controller.unlockSound,
              radius: 24,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 6)],
                ),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.volume_up_rounded, color: Colors.black, size: 14),
                  SizedBox(width: 4),
                  Text('Tap to hear',
                      style: TextStyle(color: Colors.black, fontSize: 11, fontWeight: FontWeight.w800)),
                ]),
              ),
            ),
          ),
        ],
        const SizedBox(height: 6),
        Tooltip(
          message: 'Voice chat players',
          child: InkResponse(
            onTap: () {
              controller.unlockSound();
              VoiceChatPanel.show(context, players: players, myUid: myUid);
            },
            radius: 20,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xEE140A22),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0x55D4AF37)),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.groups_rounded, color: _gold, size: 14),
                const SizedBox(width: 4),
                Text(
                  '${voice.inCall.length + 1}',
                  style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ]),
            ),
          ),
        ),
      ],
    );
  }
}

/// Who is in the call, who is talking, per-player mute and Leave.
class VoiceChatPanel extends ConsumerWidget {
  const VoiceChatPanel({super.key, required this.players, required this.myUid});

  final List<TablePlayer> players;
  final String myUid;

  static Future<void> show(BuildContext context, {required List<TablePlayer> players, required String myUid}) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF140A22),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (_) => VoiceChatPanel(players: players, myUid: myUid),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final voice = ref.watch(voiceChatProvider);
    final controller = ref.read(voiceChatProvider.notifier);
    final others = players.where((p) => p.uid != myUid).toList();

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Table voice chat',
                  style: TextStyle(color: _gold, fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              const Text(
                'Muting a player only silences them for you. Calls are not recorded.',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 12),
              for (final p in others)
                _PlayerRow(
                  player: p,
                  inCall: voice.inCall.contains(p.uid),
                  speaking: voice.speaking.contains(p.uid) && !voice.mutedByMe.contains(p.uid),
                  mutedByMe: voice.mutedByMe.contains(p.uid),
                  onToggleMute: () => controller.toggleMuteFor(p.uid),
                ),
              if (others.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('No other players yet.', style: TextStyle(color: Colors.white70)),
                ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: _red,
                  side: const BorderSide(color: _red),
                  minimumSize: const Size.fromHeight(44),
                ),
                onPressed: () {
                  controller.leave();
                  Navigator.of(context).pop();
                },
                icon: const Icon(Icons.call_end_rounded),
                label: const Text('Leave voice chat', style: TextStyle(fontSize: 15)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlayerRow extends StatelessWidget {
  const _PlayerRow({
    required this.player,
    required this.inCall,
    required this.speaking,
    required this.mutedByMe,
    required this.onToggleMute,
  });

  final TablePlayer player;
  final bool inCall;
  final bool speaking;
  final bool mutedByMe;
  final VoidCallback onToggleMute;

  @override
  Widget build(BuildContext context) {
    final status = !inCall
        ? 'Not in voice chat'
        : mutedByMe
            ? 'Muted for you'
            : speaking
                ? 'Talking'
                : 'Listening';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Icon(
          speaking ? Icons.graphic_eq_rounded : (inCall ? Icons.headset_rounded : Icons.headset_off_rounded),
          color: speaking ? _green : (inCall ? Colors.white : Colors.white38),
          size: 22,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(player.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
            Text(status, style: const TextStyle(color: Colors.white60, fontSize: 12.5)),
          ]),
        ),
        TextButton.icon(
          onPressed: onToggleMute,
          style: TextButton.styleFrom(foregroundColor: mutedByMe ? _gold : Colors.white70),
          icon: Icon(mutedByMe ? Icons.volume_off_rounded : Icons.volume_up_rounded, size: 20),
          label: Text(mutedByMe ? 'Unmute' : 'Mute'),
        ),
      ]),
    );
  }
}
