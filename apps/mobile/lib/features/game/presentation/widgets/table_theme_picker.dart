import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../../providers/table_theme_provider.dart';

Future<void> showTableThemePicker(BuildContext context, {int? players}) {
  return showDialog<void>(
    context: context,
    builder: (context) => _TableThemePicker(players: players),
  );
}

class TableThemeButton extends StatelessWidget {
  const TableThemeButton({super.key, this.players});

  final int? players;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'Table theme',
        icon: const Icon(Icons.palette_outlined,
            size: 19, color: AppColors.accent),
        visualDensity: VisualDensity.compact,
        onPressed: () => showTableThemePicker(context, players: players),
      );
}

class CompactTableHeader extends StatelessWidget {
  const CompactTableHeader({
    super.key,
    required this.detail,
    required this.status,
    required this.onMenu,
    this.players,
    this.banner,
  });

  final String detail;
  final String status;
  final VoidCallback onMenu;
  final int? players;

  /// Large turn banner shown instead of the small status line.
  final Widget? banner;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF09141A),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 2, 4, 5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('MAYA AI RUMMY',
                            style: TextStyle(
                                color: AppColors.accent,
                                fontWeight: FontWeight.bold)),
                        Text(detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11)),
                      ],
                    ),
                  ),
                  TableThemeButton(players: players),
                  IconButton(
                      tooltip: 'Game menu',
                      onPressed: onMenu,
                      icon: const Icon(Icons.menu_rounded)),
                ],
              ),
              if (banner != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: 8),
                  child: Center(child: banner),
                )
              else
                Text(status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: Colors.white70)),
            ],
          ),
        ),
      ),
    );
  }
}

class _TableThemePicker extends ConsumerWidget {
  const _TableThemePicker({this.players});

  final int? players;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(tableThemeProvider);
    return AlertDialog(
      title: const Text('Table theme'),
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      content: SizedBox(
        width: 420,
        child: Row(
          children: [
            for (final theme in RummyTableTheme.values) ...[
              if (theme != RummyTableTheme.values.first)
                const SizedBox(width: 10),
              Expanded(
                child: Semantics(
                  selected: current == theme,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: EdgeInsets.zero,
                      side: BorderSide(
                          color: current == theme
                              ? AppColors.accent
                              : AppColors.glassBorder),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () {
                      unawaited(
                          ref.read(tableThemeProvider.notifier).select(theme));
                      Navigator.pop(context);
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ClipRRect(
                          borderRadius: const BorderRadius.vertical(
                              top: Radius.circular(12)),
                          child: AspectRatio(
                            aspectRatio: 2,
                            child: Image.asset(
                              theme.backdrop(players: players),
                              fit: BoxFit.cover,
                              cacheWidth: 420,
                              excludeFromSemantics: true,
                              errorBuilder: (_, __, ___) =>
                                  const ColoredBox(color: Color(0xFF15332C)),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              vertical: 10, horizontal: 6),
                          child: Text(theme.label, textAlign: TextAlign.center),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('Close'))
      ],
    );
  }
}
