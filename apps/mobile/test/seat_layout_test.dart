import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/game/providers/table_theme_provider.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/models/table_models.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/multiplayer_opponents_layer.dart';

/// Seats are derived from the chairs painted in each backdrop. These checks
/// hold for every theme, device class and table size, so a new backdrop or a
/// bad measurement fails here instead of on a player's screen.
void main() {
  const themes = [RummyTableTheme.royalHall, RummyTableTheme.classicFelt];

  for (final theme in themes) {
    for (final mobile in [false, true]) {
      final cw = mobile
          ? MultiplayerOpponentsLayer.mobileCanvasWidth
          : MultiplayerOpponentsLayer.desktopCanvasWidth;
      final ch = mobile
          ? MultiplayerOpponentsLayer.mobileCanvasHeight
          : MultiplayerOpponentsLayer.desktopCanvasHeight;
      final label = '${theme.name} ${mobile ? 'phone' : 'desktop'}';

      for (var cap = 2; cap <= 6; cap++) {
        test('$label ${cap}p: avatars sit in their chairs', () {
          final seats = mobile
              ? MultiplayerOpponentsLayer.getMobilePositionsForPlayerCount(cap,
                  theme: theme)
              : MultiplayerOpponentsLayer.getPositionsForPlayerCount(cap,
                  theme: theme);
          expect(seats.length, cap - 1);

          for (var i = 0; i < seats.length; i++) {
            final s = seats[i];
            final cx = s.centerX!;
            final half = s.avatarHeight / 2; // avatars are square cut-outs
            // Whole avatar on the canvas.
            expect(cx - half, greaterThan(-0.02 * cw), reason: 'seat $i left edge');
            expect(cx + half, lessThan(1.02 * cw), reason: 'seat $i right edge');
            // Head rises above the backrest, body ends at the table rim.
            expect(s.avatarTop, lessThan(s.chairTop), reason: 'seat $i head');
            expect(s.avatarBottom - s.rimY, inInclusiveRange(0, 0.1 * s.avatarHeight),
                reason: 'seat $i fades out over the rim');
            // The name pod stays on screen above the head.
            expect(s.podBottom, greaterThan(ch * 0.08), reason: 'seat $i pod');
            expect(s.podBottom, lessThan(s.chairTop + s.avatarHeight * 0.1));
            if (i > 0) {
              final prev = seats[i - 1];
              // Left to right, and faces don't overlap their neighbours.
              expect(cx, greaterThan(prev.centerX!));
              final faceGap = (cx - prev.centerX!) -
                  (s.avatarHeight + prev.avatarHeight) * 0.5 * 0.7;
              expect(faceGap, greaterThan(0), reason: 'seats ${i - 1} and $i');
            }
          }
          // Mirror symmetry around the table's centre.
          for (var i = 0; i < seats.length; i++) {
            final mirror = seats[seats.length - 1 - i];
            expect(seats[i].centerX! + mirror.centerX!, closeTo(cw, cw * 0.04));
          }
        });
      }
    }
  }

  testWidgets('pods and avatars render for a full 6-player table on a phone',
      (tester) async {
    tester.view.physicalSize = const Size(1024, 491);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final opponents = [
      for (var i = 1; i <= 5; i++)
        TablePlayer(
          uid: 'p$i',
          displayName: 'Player $i',
          photoURL: '',
          seatIndex: i,
          cardCount: 13,
          status: 'ACTIVE',
          connected: true,
        ),
    ];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 1024,
          height: 491,
          child: Stack(children: [
            const Positioned.fill(
              child: MultiplayerTableArt(
                  players: 6, theme: RummyTableTheme.royalHall, isMobile: true),
            ),
            Positioned.fill(
              child: MultiplayerOpponentsLayer(
                maxPlayers: 6,
                opponents: opponents,
                currentTurnPlayerId: 'p3',
                dealerPlayerId: 'p1',
                remainingTurnSeconds: 20,
                isMobile: true,
              ),
            ),
          ]),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 1; i <= 5; i++) {
      expect(find.textContaining('Player $i'), findsWidgets);
    }
    expect(tester.takeException(), isNull);
  });
}
