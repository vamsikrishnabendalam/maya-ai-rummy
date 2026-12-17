import 'package:flutter/material.dart';
import '../../../../core/utils/responsive.dart';
import '../../../../core/widgets/table_asset_gate.dart';
import '../../providers/table_theme_provider.dart';
import 'table_backdrop.dart';

class GameTableBackground extends StatelessWidget {
  const GameTableBackground({
    super.key,
    required this.child,
    this.theme = RummyTableTheme.royalHall,
  });

  final Widget child;
  final RummyTableTheme theme;

  @override
  Widget build(BuildContext context) => TableAssetGate(
        images: [
          ...kCardImageAssets,
          theme.backdrop(mobileLandscape: Responsive.isMobileLandscape(context)),
        ],
        child: TableBackdrop(theme: theme, child: child),
      );
}
