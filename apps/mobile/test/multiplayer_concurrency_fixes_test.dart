import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:game_engine/game_engine.dart';
import 'package:maya_ai_rummy_mobile/features/auth/models/multiplayer_user.dart';
import 'package:maya_ai_rummy_mobile/features/auth/providers/auth_provider.dart';
import 'package:maya_ai_rummy_mobile/features/game/models/card_group.dart';
import 'package:maya_ai_rummy_mobile/features/game/providers/game_ui_provider.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/models/table_models.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/providers/multiplayer_providers.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/services/multiplayer_action_queue.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/services/multiplayer_service.dart';

class _MockAuthNotifier extends StateNotifier<MultiplayerUser?> implements AuthNotifier {
  _MockAuthNotifier(MultiplayerUser? user) : super(user);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _uid = 'user_cc';

ProviderContainer _container(MultiplayerService service) {
  final container = ProviderContainer(overrides: [
    authProvider.overrideWith((ref) => _MockAuthNotifier(
        MultiplayerUser(uid: _uid, displayName: 'CC', email: 'cc@example.com', coins: 1000))),
    multiplayerServiceProvider.overrideWithValue(service),
  ]);
  addTearDown(container.dispose);
  return container;
}

// 13 cards with a pure sequence (2-3-4 of hearts).
const _hand13 = [
  Card(suit: Suit.hearts, rank: Rank.two, deckIndex: 0),
  Card(suit: Suit.hearts, rank: Rank.three, deckIndex: 0),
  Card(suit: Suit.hearts, rank: Rank.four, deckIndex: 0),
  Card(suit: Suit.spades, rank: Rank.five, deckIndex: 0),
  Card(suit: Suit.spades, rank: Rank.nine, deckIndex: 0),
  Card(suit: Suit.clubs, rank: Rank.king, deckIndex: 0),
  Card(suit: Suit.clubs, rank: Rank.three, deckIndex: 0),
  Card(suit: Suit.clubs, rank: Rank.ten, deckIndex: 0),
  Card(suit: Suit.diamonds, rank: Rank.jack, deckIndex: 0),
  Card(suit: Suit.diamonds, rank: Rank.five, deckIndex: 0),
  Card(suit: Suit.diamonds, rank: Rank.king, deckIndex: 0),
  Card(suit: Suit.hearts, rank: Rank.ace, deckIndex: 0),
  Card(suit: Suit.spades, rank: Rank.queen, deckIndex: 0),
];

MultiplayerGameState _game(String gameId, {
  String jokerMode = 'CLOSED',
  String status = 'IN_PROGRESS',
  int turnNumber = 1,
  DateTime? turnDeadline,
}) {
  return MultiplayerGameState(
    gameId: gameId,
    tableId: 'table_$gameId',
    status: status,
    currentTurnPlayerId: _uid,
    turnNumber: turnNumber,
    phase: 'DRAW_PHASE',
    turnDeadline: turnDeadline ?? DateTime.now().add(const Duration(seconds: 30)),
    jokerMode: jokerMode,
    openJoker: const Card(suit: Suit.diamonds, rank: Rank.seven, deckIndex: 0),
    openPile: const [Card(suit: Suit.clubs, rank: Rank.eight, deckIndex: 1)],
    closedDeck: [
      const Card(suit: Suit.spades, rank: Rank.two, deckIndex: 1).toInt(),
      const Card(suit: Suit.spades, rank: Rank.three, deckIndex: 1).toInt(),
    ],
    closedDeckRemaining: 2,
    players: const [
      TablePlayer(uid: _uid, displayName: 'CC', photoURL: '', seatIndex: 0, cardCount: 13),
      TablePlayer(uid: 'user_other', displayName: 'Other', photoURL: '', seatIndex: 1, cardCount: 13),
    ],
    myHand: _hand13,
  );
}

void main() {
  group('C11 MultiplayerActionQueue', () {
    test('timeout is surfaced but the queue stays blocked until the request settles', () async {
      final queue = MultiplayerActionQueue(actionTimeout: const Duration(milliseconds: 30));
      final slow = Completer<String>();
      var slowSettled = false;
      var secondStartedWhileSlowRunning = false;

      final first = queue.enqueue<String>(actionType: 'SLOW', task: () async {
        final r = await slow.future;
        slowSettled = true;
        return r;
      });
      final second = queue.enqueue<String>(actionType: 'NEXT', task: () async {
        secondStartedWhileSlowRunning = !slowSettled;
        return 'next';
      });

      await expectLater(first, throwsA(isA<TimeoutException>()));
      // Timed out, but the underlying request is still running: queue must wait.
      expect(queue.isProcessing, isTrue);
      expect(queue.pendingCount, 1);

      slow.complete('late');
      expect(await second, 'next');
      expect(secondStartedWhileSlowRunning, isFalse);
    });

    test('dedupeKey collapses pending timer actions into one', () async {
      final queue = MultiplayerActionQueue();
      final gate = Completer<void>();
      var ticks = 0;
      final blocker = queue.enqueue<void>(actionType: 'USER', task: () => gate.future);
      final t1 = queue.enqueue<void>(actionType: 'TICK', dedupeKey: 'tick', task: () async => ticks++);
      final t2 = queue.enqueue<void>(actionType: 'TICK', dedupeKey: 'tick', task: () async => ticks++);
      final t3 = queue.enqueue<void>(actionType: 'TICK', dedupeKey: 'tick', task: () async => ticks++);
      expect(queue.pendingCount, 1);
      gate.complete();
      await Future.wait([blocker, t1, t2, t3]);
      expect(ticks, 1);

      // After it ran, a new tick may be queued again.
      await queue.enqueue<void>(actionType: 'TICK', dedupeKey: 'tick', task: () async => ticks++);
      expect(ticks, 2);
    });

    test('stale forceAdvanceTurnOnTimeout tick is dropped', () async {
      final service = MultiplayerService();
      const gameId = 'cc_stale_tick';
      final game = _game(gameId, jokerMode: 'OPEN', turnNumber: 5,
          turnDeadline: DateTime.now().subtract(const Duration(minutes: 1)));
      service.setMockPrivateHand(gameId, _uid, _hand13);
      service.setMockGame(game);

      await service.forceAdvanceTurnOnTimeout(gameId, expectedRound: 1, expectedTurnNumber: 4);
      expect(service.getMockGame(gameId)!.turnNumber, 5, reason: 'stale tick must not advance the turn');

      await service.forceAdvanceTurnOnTimeout(gameId, expectedRound: 1, expectedTurnNumber: 5);
      expect(service.getMockGame(gameId)!.turnNumber, 6, reason: 'current tick still advances the turn');
      service.cleanupGame(gameId);
    });
  });

  group('C9 declareHand busy result', () {
    test('returns an explicit skipped result (not isValid:true) while another request is in flight', () async {
      final service = MultiplayerService();
      final container = _container(service);
      final notifier = container.read(multiplayerGameProvider.notifier);
      notifier.state = notifier.state.copyWith(gameState: _game('cc_declare_busy'), isSubmitting: true);

      final res = await notifier.declareHand(finishCard: _hand13.first);
      expect(MultiplayerGameNotifier.isBusyDeclareResult(res), isTrue);
      expect(res!['isValid'], isNot(true));
    });
  });

  group('C8 closed joker auto-open', () {
    test('openClosedJoker never sets nor clears isSubmitting', () async {
      final service = MultiplayerService();
      final container = _container(service);
      const gameId = 'cc_joker_flag';
      final game = _game(gameId);
      service.setMockPrivateHand(gameId, _uid, _hand13);
      service.setMockGame(game);
      final notifier = container.read(multiplayerGameProvider.notifier);
      notifier.state = notifier.state.copyWith(
        gameState: game,
        cardGroups: [CardGroup(id: 'g0', type: CardGroupType.deadwood, cards: _hand13, isValid: false)],
      );

      final seen = <bool>[];
      final sub = container.listen<MultiplayerGameTableState>(multiplayerGameProvider,
          (_, next) => seen.add(next.isSubmitting));
      await notifier.openClosedJoker();
      expect(seen, everyElement(isFalse));
      expect(notifier.state.gameState!.hasPlayerOpenedJoker(_uid), isTrue);
      expect(notifier.pendingJokerReveal, game.openJoker);

      // Another request's in-flight flag must survive a joker-open (here: a
      // rejected/no-op open because the joker is already opened).
      notifier.state = notifier.state.copyWith(isSubmitting: true);
      await notifier.openClosedJoker();
      expect(notifier.state.isSubmitting, isTrue);
      sub.close();
      service.cleanupGame(gameId);
    });

    test('auto-open from the snapshot listener does not block the user draw', () async {
      final service = MultiplayerService();
      final container = _container(service);
      const gameId = 'cc_joker_auto';
      service.setMockPrivateHand(gameId, _uid, _hand13);
      service.setMockGame(_game(gameId));
      final notifier = container.read(multiplayerGameProvider.notifier);

      final submittingValues = <bool>[];
      final sub = container.listen<MultiplayerGameTableState>(multiplayerGameProvider,
          (_, next) => submittingValues.add(next.isSubmitting));
      notifier.watchGame(gameId);
      await pumpEventQueue();

      // Auto-open happened (pure sequence on deal) without touching isSubmitting.
      expect(service.getMockGame(gameId)!.hasPlayerOpenedJoker(_uid), isTrue);
      expect(submittingValues, everyElement(isFalse));

      // The player's draw goes through (previously returned silently).
      await notifier.drawFromClosed();
      await pumpEventQueue();
      expect(service.getMockGame(gameId)!.phase, 'DISCARD_PHASE');
      expect(notifier.state.cardGroups.expand((g) => g.cards), hasLength(14));

      notifier.stopWatching();
      sub.close();
      container.read(gameUIProvider.notifier).resetUI();
      service.cleanupGame(gameId);
    });
  });
}
