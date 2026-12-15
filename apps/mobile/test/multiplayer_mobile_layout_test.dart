import 'package:flutter/material.dart' hide Card;
import 'package:flutter_test/flutter_test.dart';
import 'package:game_engine/game_engine.dart';
import 'package:maya_ai_rummy_mobile/features/game/models/card_group.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/multiplayer_table_background.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/multiplayer_opponents_layer.dart';

void main() {
  group('Multiplayer Mobile Landscape Layout & Seating Tests', () {
    test('MultiplayerTableBackground resolves mobile assets when isMobileLandscape is true', () {
      expect(
        MultiplayerTableBackground.assetForMaxPlayers(2, isMobileLandscape: true),
        equals('assets/images/multiplayer_mobile_bg_2p.webp'),
      );
      expect(
        MultiplayerTableBackground.assetForMaxPlayers(3, isMobileLandscape: true),
        equals('assets/images/multiplayer_mobile_bg_3p.webp'),
      );
      expect(
        MultiplayerTableBackground.assetForMaxPlayers(4, isMobileLandscape: true),
        equals('assets/images/multiplayer_mobile_bg_4p.webp'),
      );
      expect(
        MultiplayerTableBackground.assetForMaxPlayers(5, isMobileLandscape: true),
        equals('assets/images/multiplayer_mobile_bg_5p.webp'),
      );
      expect(
        MultiplayerTableBackground.assetForMaxPlayers(6, isMobileLandscape: true),
        equals('assets/images/multiplayer_mobile_bg_6p.webp'),
      );
    });

    test('Mobile seat positions give one seat per opponent, centre seat in the middle', () {
      for (var cap = 2; cap <= 6; cap++) {
        final seats = MultiplayerOpponentsLayer.getMobilePositionsForPlayerCount(cap);
        expect(seats.length, equals(cap - 1));
      }
      final pos2p = MultiplayerOpponentsLayer.getMobilePositionsForPlayerCount(2);
      expect(pos2p.first.isCenter, isTrue);
      expect(pos2p.first.centerX, closeTo(512.0, 5));
      final pos6p = MultiplayerOpponentsLayer.getMobilePositionsForPlayerCount(6);
      expect(pos6p[2].centerX, closeTo(512.0, 15));
    });

    testWidgets('Multiplayer mobile DragTarget on Open Pile accepts drag and drop card for discard', (tester) async {
      Card? discardedCard;
      const testCard = Card(suit: Suit.clubs, rank: Rank.king, deckIndex: 0);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                DragTarget<Object>(
                  onWillAcceptWithDetails: (details) =>
                      details.data is CardDragData || details.data is Card,
                  onAcceptWithDetails: (details) {
                    if (details.data is CardDragData) {
                      discardedCard = (details.data as CardDragData).card;
                    } else if (details.data is Card) {
                      discardedCard = details.data as Card;
                    }
                  },
                  builder: (context, candidate, rejected) => Container(
                    key: const Key('mobile_open_pile_target'),
                    width: 58,
                    height: 82,
                    color: Colors.blue,
                  ),
                ),
                const SizedBox(height: 50),
                Draggable<CardDragData>(
                  data: const CardDragData(
                    card: testCard,
                    fromGroupId: 'group_0',
                    cardIndex: 0,
                  ),
                  feedback: const SizedBox(width: 58, height: 82),
                  child: Container(
                    key: const Key('mobile_hand_card'),
                    width: 58,
                    height: 82,
                    color: Colors.red,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final draggable = find.byKey(const Key('mobile_hand_card'));
      final target = find.byKey(const Key('mobile_open_pile_target'));

      final gesture = await tester.startGesture(tester.getCenter(draggable));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(target));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(discardedCard, equals(testCard));
    });

    testWidgets('Multiplayer mobile DragTarget on Finish Slot accepts drag and drop card for declare', (tester) async {
      Card? declaredCard;
      const testCard = Card(suit: Suit.diamonds, rank: Rank.queen, deckIndex: 0);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                DragTarget<Object>(
                  onWillAcceptWithDetails: (details) =>
                      details.data is CardDragData || details.data is Card,
                  onAcceptWithDetails: (details) {
                    if (details.data is CardDragData) {
                      declaredCard = (details.data as CardDragData).card;
                    } else if (details.data is Card) {
                      declaredCard = details.data as Card;
                    }
                  },
                  builder: (context, candidate, rejected) => Container(
                    key: const Key('mobile_finish_slot_target'),
                    width: 58,
                    height: 82,
                    color: Colors.amber,
                  ),
                ),
                const SizedBox(height: 50),
                Draggable<CardDragData>(
                  data: const CardDragData(
                    card: testCard,
                    fromGroupId: 'group_0',
                    cardIndex: 0,
                  ),
                  feedback: const SizedBox(width: 58, height: 82),
                  child: Container(
                    key: const Key('mobile_finish_draggable'),
                    width: 58,
                    height: 82,
                    color: Colors.purple,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final draggable = find.byKey(const Key('mobile_finish_draggable'));
      final target = find.byKey(const Key('mobile_finish_slot_target'));

      final gesture = await tester.startGesture(tester.getCenter(draggable));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(target));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(declaredCard, equals(testCard));
    });
  });
}

