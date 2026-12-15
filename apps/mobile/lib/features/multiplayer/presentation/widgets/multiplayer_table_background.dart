import 'package:flutter/material.dart';
import '../../../../core/utils/responsive.dart';
import '../../../../core/widgets/table_asset_gate.dart';
import '../../../game/presentation/widgets/table_backdrop.dart';
import '../../../game/providers/table_theme_provider.dart';

class MultiplayerTableBackground extends StatelessWidget {
  const MultiplayerTableBackground({
    super.key,
    required this.maxPlayers,
    required this.child,
    this.theme = RummyTableTheme.royalHall,
  });

  final int maxPlayers;
  final Widget child;
  final RummyTableTheme theme;

  static String assetForMaxPlayers(
    int maxPlayers, {
    bool isMobileLandscape = false,
    RummyTableTheme theme = RummyTableTheme.royalHall,
  }) => theme.backdrop(players: maxPlayers, mobileLandscape: isMobileLandscape);

  @override
  Widget build(BuildContext context) => TableAssetGate(
        images: [
          ...kCardImageAssets,
          assetForMaxPlayers(
            maxPlayers,
            theme: theme,
            isMobileLandscape: Responsive.isMobileLandscape(context),
          ),
        ],
        child: TableBackdrop(theme: theme, players: maxPlayers, child: child),
      );
}
