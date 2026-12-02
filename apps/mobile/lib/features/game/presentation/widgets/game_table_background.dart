import 'package:flutter/material.dart';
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
  Widget build(BuildContext context) => TableBackdrop(theme: theme, child: child);
}
