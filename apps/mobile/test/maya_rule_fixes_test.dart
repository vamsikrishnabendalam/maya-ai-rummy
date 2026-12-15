import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/game/models/game_settings.dart';
import 'package:maya_ai_rummy_mobile/features/game/providers/game_provider.dart';
import 'package:game_engine/game_engine.dart' show GamePhase;
import 'package:ai_engine/ai_engine.dart' show AILevel;

void main() {
  ProviderContainer start(int timer) {
    final c = ProviderContainer();
    final g = c.read(gameTableProvider.notifier);
    g.updateGameSettings(
        const GameSettings().copyWith(gameMode: 'Pool 201', turnTimerSeconds: timer));
    g.startNewGame();
    return c;
  }

  testWidgets('drop is refused once the player has drawn', (tester) async {
    final c = start(0);
    final g = c.read(gameTableProvider.notifier);
    expect(g.canHumanDrop, isTrue);
    g.drawFromClosedDeck();
    expect(g.canHumanDrop, isFalse);
    g.dropCurrentHand();
    final s = c.read(gameTableProvider);
    expect(s.isRoundOver, isFalse);
    expect(s.roundScores, isEmpty);
    expect(s.gameState.players.first.hand, hasLength(14));
    g.cancelTurnTimer();
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });

  testWidgets('first drop before drawing still costs 20', (tester) async {
    final c = start(0);
    c.read(gameTableProvider.notifier).dropCurrentHand();
    final s = c.read(gameTableProvider);
    expect(s.isRoundOver, isTrue);
    expect(s.roundScores.last.humanScore, 20);
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });

  testWidgets('turn clock freezes while paused and resumes after', (tester) async {
    final c = start(30);
    final g = c.read(gameTableProvider.notifier);
    await tester.pump(const Duration(seconds: 3));
    final before = c.read(gameTableProvider).turnSecondsRemaining;
    g.setTurnTimerPaused(true);
    await tester.pump(const Duration(seconds: 40));
    expect(c.read(gameTableProvider).turnSecondsRemaining, before);
    expect(c.read(gameTableProvider).gameState.players.first.hand, hasLength(13));
    g.setTurnTimerPaused(false);
    await tester.pump(const Duration(seconds: 2));
    expect(c.read(gameTableProvider).turnSecondsRemaining, before - 2);
    g.cancelTurnTimer();
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });

  testWidgets('no hidden game starts when the provider is created (C1)', (tester) async {
    final c = ProviderContainer();
    final s0 = c.read(gameTableProvider);
    expect(s0.gameState.phase, GamePhase.WAITING);
    await tester.pump(const Duration(seconds: 90));
    expect(c.read(gameTableProvider).gameState.phase, GamePhase.WAITING);
    c.dispose();
  });

  testWidgets('a suspended game is frozen: no clock, no Maya (C1)', (tester) async {
    final c = start(30);
    final g = c.read(gameTableProvider.notifier);
    g.drawFromClosedDeck();
    g.discardCard(c.read(gameTableProvider).gameState.players.first.hand.first);
    g.suspend(); // leave the table while Maya is about to move
    final turn = c.read(gameTableProvider).gameState.turnNumber;
    await tester.pump(const Duration(seconds: 120));
    final s = c.read(gameTableProvider);
    expect(s.gameState.turnNumber, turn, reason: 'Maya must not move after leaving');
    expect(g.needsDeal, isTrue);
    g.startNewGame();
    expect(g.isSuspended, isFalse);
    g.cancelTurnTimer();
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });

  testWidgets('a new game clears old match scores and keeps difficulty (C4)', (tester) async {
    final c = start(0);
    final g = c.read(gameTableProvider.notifier);
    g.setAILevel(AILevel.expert);
    g.dropCurrentHand();
    expect(c.read(gameTableProvider).roundScores, hasLength(1));
    g.startNewGame();
    expect(c.read(gameTableProvider).roundScores, isEmpty);
    expect(c.read(gameTableProvider).aiLevel, AILevel.expert);
    g.cancelTurnTimer();
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });

  testWidgets('next round cannot start while a round is in play (C2)', (tester) async {
    final c = start(0);
    final g = c.read(gameTableProvider.notifier);
    final before = c.read(gameTableProvider).gameState.gameId;
    g.startNextRound();
    expect(c.read(gameTableProvider).gameState.gameId, before);
    expect(g.dropCurrentHand(), isTrue);
    g.startNextRound();
    expect(c.read(gameTableProvider).isRoundOver, isFalse);
    g.startNextRound(); // double tap: ignored
    expect(c.read(gameTableProvider).roundScores, hasLength(1));
    g.cancelTurnTimer();
    await tester.pump(const Duration(seconds: 5));
    c.dispose();
  });
}
