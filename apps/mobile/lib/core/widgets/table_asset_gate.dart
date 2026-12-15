import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Every card face, the card back and both printed jokers.
final List<String> kCardImageAssets = [
  for (final suit in const ['clubs', 'diamonds', 'hearts', 'spades'])
    for (final rank in const [
      'ace', 'two', 'three', 'four', 'five', 'six', 'seven',
      'eight', 'nine', 'ten', 'jack', 'queen', 'king',
    ])
      'assets/cards/${suit}_$rank.webp',
  'assets/cards/card_back.webp',
  'assets/cards/joker_blue.webp',
  'assets/cards/joker_color.webp',
];

/// Shows a loading screen over [child] until [images] are decoded, so the
/// table never appears with blank cards that pop in one by one. Images loaded
/// once are remembered, so later rounds and rebuilds don't show it again.
class TableAssetGate extends StatefulWidget {
  const TableAssetGate({
    super.key,
    required this.images,
    required this.child,
    this.maxWait = const Duration(seconds: 15),
  });

  final List<String> images;
  final Widget child;

  /// After this long the table is shown anyway; a slow image then simply
  /// appears when it arrives.
  final Duration maxWait;

  /// Off under `flutter test`, where image decoding never finishes.
  static bool enabled = kIsWeb || !Platform.environment.containsKey('FLUTTER_TEST');

  static final Set<String> _loaded = {};

  @override
  State<TableAssetGate> createState() => _TableAssetGateState();
}

class _TableAssetGateState extends State<TableAssetGate> {
  bool _ready = false;
  bool _hidden = true; // the loading screen has faded out (or never showed)
  String? _loadingKey;
  int _done = 0;
  int _total = 1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _load();
  }

  @override
  void didUpdateWidget(TableAssetGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    _load();
  }

  void _load() {
    final missing = widget.images.where((path) => !TableAssetGate._loaded.contains(path)).toList();
    if (!TableAssetGate.enabled || missing.isEmpty) {
      _ready = true;
      return;
    }
    final key = missing.join('|');
    if (key == _loadingKey) return;
    _loadingKey = key;
    _ready = false;
    _hidden = false;
    _done = 0;
    _total = missing.length;
    unawaited(_precache(missing, key));
  }

  Future<void> _precache(List<String> paths, String key) async {
    Future<void> one(String path) async {
      try {
        await precacheImage(AssetImage(path), context);
        TableAssetGate._loaded.add(path);
      } catch (_) {
        // A missing image shouldn't keep the table hidden.
      }
      if (mounted && key == _loadingKey) setState(() => _done++);
    }

    try {
      await Future.wait(paths.map(one)).timeout(widget.maxWait);
    } on TimeoutException {
      // Show the table anyway.
    }
    if (mounted && key == _loadingKey) setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            ignoring: _ready,
            child: AnimatedOpacity(
              opacity: _ready ? 0 : 1,
              duration: const Duration(milliseconds: 350),
              onEnd: () {
                if (_ready && mounted) setState(() => _hidden = true);
              },
              child: _hidden
                  ? const SizedBox.shrink()
                  : TableLoadingScreen(progress: _total == 0 ? 1 : _done / _total),
            ),
          ),
        ),
      ],
    );
  }
}

/// Four suit pips dealt around a circle, with a progress bar.
class TableLoadingScreen extends StatefulWidget {
  const TableLoadingScreen({super.key, required this.progress});

  final double progress;

  @override
  State<TableLoadingScreen> createState() => _TableLoadingScreenState();
}

class _TableLoadingScreenState extends State<TableLoadingScreen> with SingleTickerProviderStateMixin {
  late final AnimationController _spin =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat();

  static const _gold = Color(0xFFF2CA50);
  static const _suits = [('♠', Colors.white), ('♥', Color(0xFFEF4444)), ('♣', Colors.white), ('♦', Color(0xFFEF4444))];

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          colors: [Color(0xFF1B2A1F), Color(0xFF07100B)],
          radius: 1.1,
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 120,
              height: 120,
              child: AnimatedBuilder(
                animation: _spin,
                builder: (context, _) {
                  final t = _spin.value;
                  return Stack(
                    alignment: Alignment.center,
                    children: [
                      for (var i = 0; i < _suits.length; i++)
                        _pip(i, t),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'Shuffling the deck…',
              style: TextStyle(color: _gold, fontSize: 16, fontWeight: FontWeight.w800, letterSpacing: 0.6),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: 180,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: widget.progress.clamp(0.0, 1.0),
                  minHeight: 5,
                  backgroundColor: Colors.white12,
                  color: _gold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pip(int i, double t) {
    final angle = (t + i / _suits.length) * 2 * math.pi;
    // Each pip grows as it passes the top of the circle.
    final lift = (math.sin(angle - math.pi / 2) + 1) / 2;
    final (symbol, color) = _suits[i];
    return Transform.translate(
      offset: Offset(math.cos(angle) * 38, math.sin(angle) * 38),
      child: Container(
        width: 30 + 8 * lift,
        height: 42 + 11 * lift,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xFFFFF8E7),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: _gold, width: 1.4),
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 6, offset: const Offset(0, 2))],
        ),
        child: Text(symbol, style: TextStyle(color: color == Colors.white ? Colors.black : color, fontSize: 18 + 4 * lift)),
      ),
    );
  }
}
