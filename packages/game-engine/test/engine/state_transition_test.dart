import 'package:game_engine/game_engine.dart';
import 'package:test/test.dart';

void main() {
  final fixedTime = DateTime.utc(2026, 11, 25);

  test('drawing and recycling leave previous snapshots and player views intact', () {
    final state = GameState(
      gameId: 'test-game',
      players: [
        Player(id: 'a', hand: List.generate(13, Card.fromInt)),
        Player(id: 'b', hand: List.generate(13, (index) => Card.fromInt(13 + index))),
      ],
      openPile: [Card.fromInt(26), Card.fromInt(27), Card.fromInt(28)],
      phase: GamePhase.DRAW_PHASE,
    );
    final engine = GameEngine();
    final view = engine.getPlayerView(state, 'a');
    final draw = DrawFromClosedDeck(
      gameId: state.gameId, playerId: 'a', sequenceNumber: 1, timestamp: fixedTime,
    );
    final next = engine.processAction(state, draw);

    expect(state.phase, GamePhase.DRAW_PHASE);
    expect(state.players.first.hand, hasLength(13));
    expect(state.closedDeck, isEmpty);
    expect(state.openPile.map((card) => card.toInt()), [26, 27, 28]);
    expect(view.players.first.hand, hasLength(13));
    expect(view.players.last.hand, isEmpty);
    expect(next.phase, GamePhase.DISCARD_PHASE);
    expect(next.players.first.hand, hasLength(14));
    expect(next.openPile.single.toInt(), 28);
    expect({next.closedDeck.single.toInt(), next.players.first.hand.last.toInt()}, {26, 27});
    expect(engine.processAction(state, draw).players.first.hand.last, next.players.first.hand.last);
  });

  test('a declaration cannot use a physical card in multiple groups', () {
    final groups = [
      [1, 2, 3], [1, 2, 3], [8, 21, 34, 47], [23, 36, 49],
    ].map((group) => group.map(Card.fromInt).toList()).toList();
    final result = DeclarationValidator().validate(groups, Card.fromInt(51));
    expect(result.isValid, isFalse);
    expect(result.errorMessage, contains('more than once'));
  });

  test('settlement scores use optimal disjoint melds beyond the grouping heuristic', () {
    final fixtures = [
      (cards: [80, 13, 57, 39, 24, 25, 29, 61, 62, 99, 90, 50, 96], joker: 67, score: 27),
      (cards: [0, 3, 11, 19, 15, 52, 9, 41, 31, 30, 32, 17, 26], joker: 39, score: 4),
    ];
    for (final fixture in fixtures) {
      expect(HandPartitioner.calculateOptimalDeadwood(
        fixture.cards.map(Card.fromInt).toList(), Card.fromInt(fixture.joker),
      ), fixture.score);
    }
  });

  test('the engine checks the dealt cards and removes the finish card on declaration', () {
    final groups = [
      [1, 2, 3], [14, 15, 16], [8, 21, 34, 47], [23, 36, 49],
    ].map((group) => group.map(Card.fromInt).toList()).toList();
    final finish = Card.fromInt(45);
    final state = GameState(
      gameId: 'test-game', phase: GamePhase.DISCARD_PHASE,
      wildJoker: Card.fromInt(51), cardDrawnFromOpenThisTurn: finish,
      players: [Player(id: 'a', hand: [...groups.expand((group) => group), finish]), Player(id: 'b')],
    );
    final engine = GameEngine();
    final next = engine.processAction(state, DeclareHand(
      groups, gameId: state.gameId, playerId: 'a', sequenceNumber: 1, timestamp: fixedTime,
    ));
    expect(next.phase, GamePhase.COMPLETE);
    expect(next.openPile.single, finish);
    expect(next.players.first.hand, hasLength(13));
    expect(state.players.first.hand, hasLength(14));
  });
}
