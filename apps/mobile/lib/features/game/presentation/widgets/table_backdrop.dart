import 'package:flutter/material.dart';

import '../../../../core/utils/responsive.dart';
import '../../providers/table_theme_provider.dart';

class TableBackdrop extends StatelessWidget {
  const TableBackdrop(
      {super.key, required this.theme, required this.child, this.players});

  final RummyTableTheme theme;
  final Widget child;
  final int? players;

  @override
  Widget build(BuildContext context) {
    final mobileLandscape = Responsive.isMobileLandscape(context);
    final royal = RummyTableTheme.royalHall.backdrop(
      players: players,
      mobileLandscape: mobileLandscape,
    );
    final isClassic = theme == RummyTableTheme.classicFelt;
    final image = Image.asset(
      theme.backdrop(players: players, mobileLandscape: mobileLandscape),
      fit: isClassic ? BoxFit.fill : BoxFit.cover,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      excludeFromSemantics: true,
      errorBuilder: (_, __, ___) => Image.asset(
        isClassic ? royal : royal.replaceAll('.webp', '.png'),
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        errorBuilder: (_, __, ___) =>
            const ColoredBox(color: Color(0xFF102822)),
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: isClassic
              ? ColoredBox(
                  color: const Color(0xFF101B18),
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: mobileLandscape ? 1024 / 491 : 1754 / 896,
                      child: image,
                    ),
                  ),
                )
              : image,
        ),
        child,
      ],
    );
  }
}
