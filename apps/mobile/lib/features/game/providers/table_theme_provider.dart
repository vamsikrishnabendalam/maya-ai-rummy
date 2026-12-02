import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum RummyTableTheme {
  royalHall('Royal Hall'),
  classicFelt('Classic Felt');

  const RummyTableTheme(this.label);

  final String label;

  String backdrop({int? players, bool mobileLandscape = false}) {
    if (this == classicFelt) {
      final layout = players == null ? 'maya' : '${players.clamp(2, 6)}p';
      final prefix = mobileLandscape ? 'classic_felt_mobile' : 'classic_felt';
      return 'assets/images/${prefix}_$layout.webp';
    }
    if (players == null) {
      return mobileLandscape
          ? 'assets/images/maya_ai_mobile_bg.webp'
          : 'assets/images/maya_ai_table_bg.webp';
    }
    final capacity = players >= 2 && players <= 6 ? players : 6;
    final prefix = mobileLandscape ? 'multiplayer_mobile_bg' : 'multiplayer_bg';
    return 'assets/images/${prefix}_${capacity}p.webp';
  }
}

final tableThemeProvider =
    StateNotifierProvider<TableThemeNotifier, RummyTableTheme>(
  (ref) => TableThemeNotifier(),
);

class TableThemeNotifier extends StateNotifier<RummyTableTheme> {
  TableThemeNotifier() : super(RummyTableTheme.royalHall) {
    unawaited(_restore());
  }

  static const preferenceKey = 'maya_rummy_table_theme';
  final _preferences = SharedPreferences.getInstance();
  Future<void> _pendingSave = Future<void>.value();
  var _changed = false;

  Future<void> _restore() async {
    try {
      final stored = (await _preferences).getString(preferenceKey);
      if (mounted && !_changed) {
        state = RummyTableTheme.values.firstWhere(
          (theme) => theme.name == stored,
          orElse: () => RummyTableTheme.royalHall,
        );
      }
    } catch (error) {
      debugPrint('Could not restore the table theme: $error');
    }
  }

  Future<void> select(RummyTableTheme theme) {
    _changed = true;
    state = theme;
    _pendingSave = _pendingSave.then((_) async {
      try {
        await (await _preferences).setString(preferenceKey, theme.name);
      } catch (error) {
        debugPrint('Could not save the table theme: $error');
      }
    });
    return _pendingSave;
  }
}
