import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

/// Whose turn it is, and what to do next, in large real-pixel text.
///
/// Beta players found the old 9–11 px status text unreadable on phones (the
/// table canvas is scaled down to ~65–80%), so this banner is always drawn
/// outside the scaled canvas, at a fixed readable size.
enum TurnBannerState {
  /// The local player must act.
  mine,

  /// Someone else is playing.
  opponent,

  /// Needs attention but isn't a normal turn (a declaration to answer).
  alert,

  /// Round or match finished.
  idle,
}

class TurnBanner extends StatefulWidget {
  const TurnBanner({
    super.key,
    required this.headline,
    required this.hint,
    required this.state,
    this.secondsLeft = 0,
    this.onTap,
    this.scale = 1.0,
  });

  /// Short and loud, e.g. "YOUR TURN", "MAYA'S TURN", "PRIYA'S TURN".
  final String headline;

  /// The next step, e.g. "Draw from the Closed Deck or Open Pile".
  final String hint;
  final TurnBannerState state;

  /// Turn clock; 0 hides it.
  final int secondsLeft;
  final VoidCallback? onTap;

  /// 1.0 on phones (16 px headline); larger screens pass ~1.12–1.25.
  final double scale;

  /// Splits the table's status text into a headline and a hint.
  static ({String headline, String hint}) splitMessage(
    String message, {
    required bool isMine,
    required String opponentName,
  }) {
    var hint = message.trim();
    for (final prefix in ['Your Turn!', 'Your turn!', 'Your Turn', 'Your turn']) {
      if (hint.startsWith(prefix)) {
        hint = hint.substring(prefix.length).trim();
        break;
      }
    }
    final headline = isMine
        ? 'YOUR TURN'
        : '${opponentName.toUpperCase()}${opponentName.toUpperCase().endsWith('S') ? "'" : "'S"} TURN';
    return (headline: headline, hint: hint);
  }

  @override
  State<TurnBanner> createState() => _TurnBannerState();
}

class _TurnBannerState extends State<TurnBanner> {
  @override
  void didUpdateWidget(TurnBanner old) {
    super.didUpdateWidget(old);
    // A nudge when the turn arrives and when time is running out.
    if (widget.state == TurnBannerState.mine && old.state != TurnBannerState.mine) {
      HapticFeedback.mediumImpact();
    } else if (widget.state == TurnBannerState.mine &&
        widget.secondsLeft != old.secondsLeft &&
        (widget.secondsLeft == 10 || widget.secondsLeft == 5)) {
      HapticFeedback.heavyImpact();
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final s = w.scale;
    final urgent = w.state == TurnBannerState.mine && w.secondsLeft > 0 && w.secondsLeft <= 5;
    final warning = w.state == TurnBannerState.mine && w.secondsLeft > 5 && w.secondsLeft <= 10;

    final (List<Color> fill, Color border, Color headColor) = switch (w.state) {
      TurnBannerState.mine => (
          const [Color(0xF2065F46), Color(0xF2047857)],
          urgent
              ? const Color(0xFFEF4444)
              : (warning ? const Color(0xFFF59E0B) : const Color(0xFF34D399)),
          Colors.white,
        ),
      TurnBannerState.opponent => (
          const [Color(0xF21E293B), Color(0xF2273449)],
          const Color(0xFF94A3B8),
          const Color(0xFFE2E8F0),
        ),
      TurnBannerState.alert => (
          const [Color(0xF2713F12), Color(0xF28A4B0F)],
          const Color(0xFFFBBF24),
          const Color(0xFFFEF3C7),
        ),
      TurnBannerState.idle => (
          const [Color(0xF20F172A), Color(0xF21E293B)],
          const Color(0x99F2CA50),
          const Color(0xFFFDE68A),
        ),
    };
    final timerColor = urgent
        ? const Color(0xFFFCA5A5)
        : (warning ? const Color(0xFFFCD34D) : const Color(0xFFD1FAE5));

    final banner = AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      constraints: BoxConstraints(minHeight: 34 * s),
      padding: EdgeInsets.symmetric(horizontal: 14 * s, vertical: 5 * s),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: fill),
        borderRadius: BorderRadius.circular(20 * s),
        border: Border.all(color: border, width: 2),
        boxShadow: [
          BoxShadow(
            color: (w.state == TurnBannerState.mine ? border : Colors.black)
                .withValues(alpha: w.state == TurnBannerState.mine ? 0.45 : 0.5),
            blurRadius: 12,
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            w.headline,
            maxLines: 1,
            style: GoogleFonts.outfit(
              fontSize: 16 * s,
              fontWeight: FontWeight.w900,
              color: headColor,
              letterSpacing: 0.6,
              height: 1.1,
            ),
          ),
          if (w.hint.isNotEmpty) ...[
            SizedBox(width: 10 * s),
            Flexible(
              child: Text(
                w.hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.outfit(
                  fontSize: 13 * s,
                  fontWeight: FontWeight.w600,
                  color: headColor.withValues(alpha: 0.92),
                  height: 1.1,
                ),
              ),
            ),
          ],
          if (w.secondsLeft > 0 && w.state == TurnBannerState.mine) ...[
            SizedBox(width: 10 * s),
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * s, vertical: 2 * s),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.28),
                borderRadius: BorderRadius.circular(10 * s),
              ),
              child: Text(
                '${w.secondsLeft}s',
                style: GoogleFonts.jetBrainsMono(
                  fontSize: 15 * s,
                  fontWeight: FontWeight.w800,
                  color: timerColor,
                  height: 1.1,
                ),
              ),
            ),
          ],
        ],
      ),
    );

    // Ignores the system text scale: the sizes above are already the
    // readable minimum and the banner has a fixed slot.
    final fixed = MediaQuery.withNoTextScaling(child: banner);
    final labelled = Semantics(
      liveRegion: true,
      label: '${w.headline}. ${w.hint}',
      child: fixed,
    );
    if (w.onTap == null) return labelled;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: w.onTap,
      child: labelled,
    );
  }
}
