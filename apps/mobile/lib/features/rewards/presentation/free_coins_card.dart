import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/free_coins_provider.dart';

/// "Watch a video, get free coins": today's videos left, a countdown between
/// videos, and a short celebration when coins land.
class FreeCoinsCard extends ConsumerStatefulWidget {
  const FreeCoinsCard({super.key});

  @override
  ConsumerState<FreeCoinsCard> createState() => _FreeCoinsCardState();
}

class _FreeCoinsCardState extends ConsumerState<FreeCoinsCard> {
  static const _gold = Color(0xFFF2CA50);
  Timer? _tick;
  Timer? _celebrationEnd;

  @override
  void dispose() {
    _tick?.cancel();
    _celebrationEnd?.cancel();
    super.dispose();
  }

  void _syncTicker(FreeCoinsState state) {
    final counting = state.nextAt != null && DateTime.now().isBefore(state.nextAt!);
    if (counting && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final next = ref.read(freeCoinsProvider).nextAt;
        if (next == null || !DateTime.now().isBefore(next)) {
          _tick?.cancel();
          _tick = null;
        }
        setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(freeCoinsProvider);
    final controller = ref.read(freeCoinsProvider.notifier);

    ref.listen<FreeCoinsState>(freeCoinsProvider, (previous, next) {
      final message = next.message;
      if (message != null && message != previous?.message) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(message), behavior: SnackBarBehavior.floating));
        controller.clearMessage();
      }
      if (next.phase == FreeCoinsPhase.granted && previous?.phase != FreeCoinsPhase.granted) {
        _celebrationEnd?.cancel();
        _celebrationEnd = Timer(const Duration(milliseconds: 2600), controller.acknowledge);
      }
    });
    _syncTicker(state);

    final now = DateTime.now();
    final used = state.remaining == null ? 0 : (state.dailyLimit - state.remaining!).clamp(0, state.dailyLimit);
    final waiting = state.nextAt != null && now.isBefore(state.nextAt!);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF3B1E5E), Color(0xFF1C1038)],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _gold.withValues(alpha: state.phase == FreeCoinsPhase.granted ? 0.9 : 0.45), width: 1.4),
        boxShadow: [
          if (state.phase == FreeCoinsPhase.granted)
            BoxShadow(color: _gold.withValues(alpha: 0.45), blurRadius: 18, spreadRadius: 1),
        ],
      ),
      child: Stack(
        children: [
          // Two lines, so nothing overflows on a 360 dp phone: what it is,
          // then today's progress and the button.
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _icon(),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Free coins',
                            style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800)),
                        const SizedBox(height: 2),
                        Text(
                          state.refusal ?? 'Watch a short video and get +${state.coinsPerVideo} coins.',
                          style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: state.remaining != null && !_signedOut(state)
                        ? Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(fit: BoxFit.scaleDown, child: _progress(used, state.dailyLimit)),
                          )
                        : const SizedBox.shrink(),
                  ),
                  const SizedBox(width: 10),
                  _button(state, controller, now, waiting),
                ],
              ),
            ],
          ),
          if (state.phase == FreeCoinsPhase.granted)
            Positioned.fill(child: _Celebration(coins: state.lastReward ?? state.coinsPerVideo)),
        ],
      ),
    );
  }

  /// Guests and signed-out players: no progress to show.
  static bool _signedOut(FreeCoinsState state) => state.refusal?.contains('Sign in') ?? false;

  Widget _icon() => Container(
        width: 46,
        height: 46,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const RadialGradient(colors: [Color(0xFFFFE08A), Color(0xFFD4A017)]),
          boxShadow: [BoxShadow(color: _gold.withValues(alpha: 0.4), blurRadius: 10)],
        ),
        child: const Icon(Icons.play_arrow_rounded, color: Color(0xFF3B1E5E), size: 30),
      );

  Widget _progress(int used, int limit) => Row(
        children: [
          for (var i = 0; i < limit; i++)
            Container(
              width: 16,
              height: 6,
              margin: const EdgeInsets.only(right: 4),
              decoration: BoxDecoration(
                color: i < used ? _gold : Colors.white.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          const SizedBox(width: 4),
          Text('$used/$limit today', style: const TextStyle(color: Colors.white54, fontSize: 10.5)),
        ],
      );

  Widget _button(FreeCoinsState state, FreeCoinsController controller, DateTime now, bool waiting) {
    final String label;
    Widget? leading;
    switch (state.phase) {
      case FreeCoinsPhase.starting:
        label = 'Loading';
        leading = _spinner();
      case FreeCoinsPhase.watching:
        label = 'Playing';
        leading = _spinner();
      case FreeCoinsPhase.claiming:
        label = 'Adding';
        leading = _spinner();
      case FreeCoinsPhase.granted:
        label = 'Added!';
        leading = const Icon(Icons.check_circle_rounded, size: 16);
      case FreeCoinsPhase.idle:
        if (waiting) {
          final seconds = state.nextAt!.difference(now).inSeconds + 1;
          label = 'Next in ${seconds}s';
          leading = const Icon(Icons.timer_outlined, size: 16);
        } else if (_signedOut(state)) {
          label = 'Sign in first';
          leading = const Icon(Icons.lock_outline_rounded, size: 16);
        } else if (state.remaining == 0) {
          label = 'Done today';
          leading = const Icon(Icons.nights_stay_rounded, size: 16);
        } else if (state.refusal != null) {
          label = 'Unavailable';
          leading = const Icon(Icons.block_rounded, size: 16);
        } else {
          label = 'Watch';
          leading = const Icon(Icons.smart_display_rounded, size: 16);
        }
    }
    final enabled = state.canWatch(now);
    return Semantics(
      button: true,
      label: enabled ? 'Watch a video for ${state.coinsPerVideo} free coins' : label,
      child: ElevatedButton(
        onPressed: enabled ? controller.watchVideo : null,
        style: ElevatedButton.styleFrom(
          backgroundColor: _gold,
          foregroundColor: Colors.black,
          disabledBackgroundColor: Colors.white.withValues(alpha: 0.12),
          disabledForegroundColor: Colors.white70,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          textStyle: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          leading,
          const SizedBox(width: 6),
          Text(label),
        ]),
      ),
    );
  }

  Widget _spinner() => const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70),
      );
}

/// "+100 🪙" rising and fading over the card.
class _Celebration extends StatelessWidget {
  const _Celebration({required this.coins});

  final int coins;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 1800),
        curve: Curves.easeOutCubic,
        builder: (context, t, _) {
          final opacity = t < 0.75 ? 1.0 : (1 - (t - 0.75) / 0.25);
          return Align(
            alignment: Alignment(0, 0.4 - t * 0.9),
            child: Opacity(
              opacity: opacity.clamp(0.0, 1.0),
              child: Transform.scale(
                scale: 0.7 + 0.5 * Curves.elasticOut.transform(t.clamp(0.0, 1.0)),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1C1038),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0xFFF2CA50), width: 1.5),
                  ),
                  child: Text('+$coins 🪙',
                      style: const TextStyle(color: Color(0xFFF2CA50), fontSize: 18, fontWeight: FontWeight.w900)),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
