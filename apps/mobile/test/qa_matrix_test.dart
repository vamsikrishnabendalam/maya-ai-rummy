// QA matrix: Maya AI and multiplayer tables across every player count, game
// mode, joker mode, table theme, avatar and screen size.
//
// Each configuration is its own test so a failure names the exact combination.
// Layout errors (RenderFlex overflow etc.) are collected per test instead of
// aborting, and card conservation is checked after every action.
import 'dart:convert';

import 'package:flutter/material.dart' hide Card;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:game_engine/game_engine.dart';
import 'package:maya_ai_rummy_mobile/features/auth/models/avatar_catalog.dart';
import 'package:maya_ai_rummy_mobile/features/auth/models/multiplayer_user.dart';
import 'package:maya_ai_rummy_mobile/features/auth/providers/auth_provider.dart';
import 'package:maya_ai_rummy_mobile/features/game/models/game_settings.dart';
import 'package:maya_ai_rummy_mobile/features/game/presentation/screens/game_table_screen.dart';
import 'package:maya_ai_rummy_mobile/features/game/presentation/widgets/game_table_background.dart';
import 'package:maya_ai_rummy_mobile/features/game/providers/game_provider.dart';
import 'package:maya_ai_rummy_mobile/features/game/providers/table_theme_provider.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/screens/multiplayer_table_screen.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/multiplayer_opponents_layer.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/multiplayer_table_background.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/providers/multiplayer_providers.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/services/multiplayer_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SignedIn extends StateNotifier<MultiplayerUser?> implements AuthNotifier {
  _SignedIn(super.state);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Screen sizes in logical pixels: desktop, laptop, tablet, phones (landscape
/// is the app's locked orientation; portrait covers the web build).
const viewports = <String, Size>{
  'desktop-1920x1080': Size(1920, 1080),
  'laptop-1366x768': Size(1366, 768),
  'tablet-1024x768': Size(1024, 768),
  'phone-land-915x412': Size(915, 412),
  'phone-land-844x390': Size(844, 390),
  'phone-land-667x375': Size(667, 375),
  'phone-portrait-390x844': Size(390, 844),
};

const mayaModes = ['Points Rummy', 'Pool 101', 'Pool 201', 'Pool 301', 'Best of 2 Deals'];

/// Collects Flutter framework errors (overflows, exceptions in build/paint)
/// for the duration of a test body.
Future<List<String>> collectErrors(Future<void> Function() body) async {
  final errors = <String>[];
  final previous = FlutterError.onError;
  FlutterError.onError = (details) {
    final text = details.exceptionAsString().split('\n').first;
    // Font downloads are unavailable in tests; not a product error.
    if (text.contains('google_fonts') || text.contains('Failed to load font')) return;
    if (!errors.contains(text) && const bool.fromEnvironment('QA_VERBOSE')) {
      debugPrint('QA_DETAIL ${details.toString()}');
    }
    errors.add(text);
  };
  try {
    await body();
  } finally {
    FlutterError.onError = previous;
  }
  return errors;
}

void setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
}

List<int> ints(Iterable<Card> cards) => cards.map((c) => c.toInt()).toList()..sort();

// ---------------------------------------------------------------------------
// Maya AI
// ---------------------------------------------------------------------------

void checkMayaInvariants(GameTableState s, Set<int> baseline, String where) {
  final g = s.gameState;
  final human = g.players.firstWhere((p) => p.id == 'human_player').hand;
  final bot = g.players.firstWhere((p) => p.id == 'ai_bot_1').hand;
  final all = [...human, ...bot, ...g.openPile, ...g.closedDeck];
  final ids = ints(all);
  expect(ids.toSet().length, ids.length, reason: '$where: duplicate card in play');
  expect(ids.toSet(), baseline, reason: '$where: cards appeared or vanished');
  expect(ints(s.cardGroups.expand((group) => group.cards)), ints(human),
      reason: '$where: on-screen hand differs from engine hand');
  if (!s.isRoundOver && !s.isAwaitingHumanDeclarationShow) {
    final humanDiscarding = g.currentPlayerIndex == 0 && g.phase == GamePhase.DISCARD_PHASE;
    final botDiscarding = g.currentPlayerIndex == 1 && g.phase == GamePhase.DISCARD_PHASE;
    expect(human.length, humanDiscarding ? 14 : 13, reason: '$where: human hand size');
    expect(bot.length, botDiscarding ? 14 : 13, reason: '$where: Maya hand size');
  }
}

Card pickDiscard(GameTableState s) {
  final hand = s.gameState.players.first.hand;
  final drawnOpen = s.gameState.cardDrawnFromOpenThisTurn;
  final candidates = hand.where((c) => c != drawnOpen && !c.isPrintedJoker).toList()
    ..sort((a, b) => (b.rank?.index ?? 0).compareTo(a.rank?.index ?? 0));
  return candidates.first;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('Maya AI matrix', () {
    for (final vp in viewports.entries) {
      for (final theme in RummyTableTheme.values) {
        for (final mode in mayaModes) {
          for (final joker in ['OPEN', 'CLOSED']) {
            testWidgets('Maya | ${vp.key} | ${theme.label} | $mode | $joker joker', (tester) async {
              setViewport(tester, vp.value);
              addTearDown(tester.view.resetPhysicalSize);
              addTearDown(tester.view.resetDevicePixelRatio);
              final container = ProviderContainer();
              addTearDown(container.dispose);

              final errors = await collectErrors(() async {
                await container.read(tableThemeProvider.notifier).select(theme);
                await tester.pumpWidget(UncontrolledProviderScope(
                  container: container,
                  child: const MaterialApp(home: GameTableScreen()),
                ));
                await tester.pump();
                final game = container.read(gameTableProvider.notifier);
                game.updateGameSettings(const GameSettings().copyWith(
                    gameMode: mode, jokerMode: joker, turnTimerSeconds: 0));
                game.startNewGame();
                game.cancelTurnTimer();
                await tester.pump(const Duration(milliseconds: 400));

                expect(tester.widget<GameTableBackground>(find.byType(GameTableBackground)).theme, theme);
                expect(find.text('Sort Hand'), findsWidgets, reason: 'Sort Hand button');
                expect(find.textContaining('Drop'), findsWidgets, reason: 'Drop button');

                var s = container.read(gameTableProvider);
                final baseline = ints([
                  ...s.gameState.players.expand((p) => p.hand),
                  ...s.gameState.openPile,
                  ...s.gameState.closedDeck,
                ]).toSet();
                expect(baseline.length, inInclusiveRange(53, 54), reason: 'one 54-card deck');
                checkMayaInvariants(s, baseline, 'deal');

                // Play up to 8 full turns (human then Maya) or until the round ends.
                bool roundLive() {
                  final x = container.read(gameTableProvider);
                  return !x.isRoundOver && !x.isAwaitingHumanDeclarationShow;
                }
                for (var turn = 1; turn <= 8 && roundLive(); turn++) {
                  s = container.read(gameTableProvider);
                  expect(game.isHumanTurn, isTrue, reason: 'turn $turn should be the human\'s');
                  if (turn.isOdd || s.gameState.openPile.isEmpty) {
                    game.drawFromClosedDeck();
                  } else {
                    game.drawFromOpenDeck();
                  }
                  await tester.pump(const Duration(milliseconds: 200));
                  s = container.read(gameTableProvider);
                  checkMayaInvariants(s, baseline, 'turn $turn after draw');
                  game.discardCard(pickDiscard(s));
                  await tester.pump(const Duration(milliseconds: 200));
                  checkMayaInvariants(container.read(gameTableProvider), baseline, 'turn $turn after discard');
                  // Maya draws after 1.0 s and discards 1.1 s later.
                  for (var i = 0; i < 6; i++) {
                    await tester.pump(const Duration(milliseconds: 500));
                  }
                  checkMayaInvariants(container.read(gameTableProvider), baseline, 'turn $turn after Maya');
                }
                // Finish the round: submit our show if Maya declared, otherwise drop.
                s = container.read(gameTableProvider);
                final scoresBefore = s.roundScores.length;
                if (s.isAwaitingHumanDeclarationShow) {
                  game.submitHumanDeclarationShow();
                } else if (!s.isRoundOver && game.isHumanTurn && game.isDrawPhase) {
                  game.dropCurrentHand();
                }
                await tester.pump(const Duration(seconds: 2));
                s = container.read(gameTableProvider);
                if (s.roundScores.length > scoresBefore) {
                  final r = s.roundScores.last;
                  expect(r.humanScore, inInclusiveRange(0, 80), reason: 'human round score within cap');
                  expect(r.aiScore, inInclusiveRange(0, 80), reason: 'Maya round score within cap');
                  expect(r.humanScore == 0 || r.aiScore == 0, isTrue, reason: 'someone wins the round with 0');
                  expect(r.cumulativeHumanScore, s.totalHumanScore);
                  expect(r.cumulativeAiScore, s.totalAiScore);
                }
                game.cancelTurnTimer();
              });

              await tester.pumpWidget(const SizedBox());
              await tester.pump(const Duration(seconds: 5));
              expect(errors.toSet().toList(), isEmpty, reason: 'layout/runtime errors');
            });
          }
        }
      }
    }
  });

  group('Maya AI scoring and tournament flow', () {
    for (final mode in mayaModes) {
      testWidgets('drops until the match ends | $mode', (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final game = container.read(gameTableProvider.notifier);
        game.updateGameSettings(const GameSettings().copyWith(gameMode: mode, turnTimerSeconds: 0));
        game.startNewGame();
        var rounds = 0;
        while (!container.read(gameTableProvider).isTournamentOver && rounds < 30) {
          rounds++;
          // The dealer alternates, so Maya opens every other deal: let her play first.
          for (var i = 0; i < 10 && !game.isHumanTurn && !container.read(gameTableProvider).isRoundOver; i++) {
            await tester.pump(const Duration(milliseconds: 500));
          }
          if (container.read(gameTableProvider).isAwaitingHumanDeclarationShow ||
              container.read(gameTableProvider).isRoundOver) {
            fail('Maya ended round $rounds on her opening turn; rerun (rare)');
          }
          final s = container.read(gameTableProvider);
          expect(game.isHumanTurn, isTrue, reason: 'round $rounds reaches the human');
          final first = game.isHumanFirstDrop;
          final before = s.totalHumanScore;
          game.dropCurrentHand();
          final after = container.read(gameTableProvider);
          expect(after.isRoundOver, isTrue);
          expect(after.totalHumanScore - before, first ? 20 : 40, reason: 'drop penalty round $rounds');
          expect(after.roundScores.last.aiScore, 0, reason: 'Maya scores 0 when the human drops');
          if (!after.isTournamentOver) {
            game.startNextRound();
            await tester.pump(const Duration(seconds: 2));
            game.cancelTurnTimer();
          }
        }
        final end = container.read(gameTableProvider);
        final limit = const GameSettings().copyWith(gameMode: mode).eliminationScore;
        switch (mode) {
          case 'Points Rummy':
            expect(rounds, 1);
          case 'Best of 2 Deals':
            expect(rounds, 2);
          default:
            expect(end.totalHumanScore, greaterThanOrEqualTo(limit));
            expect(end.isHumanEliminated, isTrue);
            expect(rounds, (limit / 20).ceil(), reason: 'first-drop each round: 20 pts');
        }
        expect(end.isHumanTournamentWinner, isFalse);
        game.cancelTurnTimer();
        await tester.pump(const Duration(seconds: 5));
      });
    }

    testWidgets('a middle drop costs 40 and the turn timer auto-plays a missed turn', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final game = container.read(gameTableProvider.notifier);
      game.updateGameSettings(const GameSettings().copyWith(gameMode: 'Points Rummy', turnTimerSeconds: 30));
      game.startNewGame();
      game.drawFromClosedDeck();
      game.discardCard(pickDiscard(container.read(gameTableProvider)));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(game.isHumanTurn, isTrue);
      // Let the 30 s timer run out on the human's draw phase.
      final turnBefore = container.read(gameTableProvider).gameState.turnNumber;
      await tester.pump(const Duration(seconds: 31));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      final s = container.read(gameTableProvider);
      // Maya mode: an expired draw phase auto-draws for the player and restarts the clock.
      expect(s.gameState.turnNumber, turnBefore);
      expect(s.gameState.players.first.hand, hasLength(14), reason: 'timer expiry auto-draws');
      // Discard, let Maya play, then take a legal middle drop before drawing.
      game.discardCard(pickDiscard(s));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      final s2 = container.read(gameTableProvider);
      if (!s2.isRoundOver && !s2.isAwaitingHumanDeclarationShow && game.isHumanTurn) {
        final before = s2.totalHumanScore;
        game.dropCurrentHand();
        expect(container.read(gameTableProvider).totalHumanScore - before, 40);
      }
      game.cancelTurnTimer();
      await tester.pump(const Duration(seconds: 5));
    });
  });

  // -------------------------------------------------------------------------
  // Avatars
  // -------------------------------------------------------------------------

  group('Avatars', () {
    final catalog = [AvatarCatalog.defaultAvatar, ...AvatarCatalog.femaleAvatars, ...AvatarCatalog.maleAvatars];

    test('every catalog avatar has a bundled full image and thumbnail', () async {
      final missing = <String>[];
      for (final a in catalog) {
        for (final path in [a.assetPath, a.thumbPath]) {
          try {
            final bytes = await rootBundle.load(path);
            if (bytes.lengthInBytes < 1000) missing.add('$path (too small)');
          } catch (_) {
            missing.add(path);
          }
        }
        expect(AvatarCatalog.find(a.id)?.id, a.id, reason: 'lookup by id');
        expect(AvatarCatalog.isPreset(a.id), isTrue);
      }
      expect(missing, isEmpty);
      expect(catalog.map((a) => a.id).toSet().length, catalog.length, reason: 'avatar ids are unique');
    });

    // Seat every avatar at 6-player tables (5 opponents each) on desktop and phone.
    final ids = catalog.map((a) => a.id).toList();
    final chunks = [for (var i = 0; i < ids.length; i += 5) ids.sublist(i, (i + 5).clamp(0, ids.length))];
    for (final vp in ['desktop-1920x1080', 'phone-land-844x390']) {
      for (var c = 0; c < chunks.length; c++) {
        testWidgets('avatars seated | $vp | batch ${c + 1}: ${chunks[c].join(', ')}', (tester) async {
          final errors = await collectErrors(() => _playMultiplayer(tester,
              seats: chunks[c].length + 1, theme: RummyTableTheme.royalHall, size: viewports[vp]!,
              opponentPhotos: chunks[c], playTurns: false));
          expect(errors.toSet().toList(), isEmpty);
        });
      }
    }

    final tinyPng = base64Encode(const [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ]);
    final bigPhoto = 'data:image/png;base64,${'A' * 4000}';
    final customPhotos = <String, String>{
      'valid data-URL photo': 'data:image/png;base64,$tinyPng',
      'photo truncated to 2048 chars by the server': bigPhoto.substring(0, 2048),
      'unknown preset id': 'not_a_real_avatar',
      'empty photo': '',
    };
    for (final entry in customPhotos.entries) {
      testWidgets('custom avatar | ${entry.key}', (tester) async {
        final errors = await collectErrors(() => _playMultiplayer(tester,
            seats: 2, theme: RummyTableTheme.classicFelt, size: viewports['laptop-1366x768']!,
            opponentPhotos: [entry.value], playTurns: false));
        expect(errors.toSet().toList(), isEmpty);
      });
    }
  });

  // -------------------------------------------------------------------------
  // Multiplayer
  // -------------------------------------------------------------------------

  group('Multiplayer matrix', () {
    for (var seats = 2; seats <= 6; seats++) {
      for (final theme in RummyTableTheme.values) {
        for (final vp in viewports.entries) {
          testWidgets('Multiplayer | ${seats}P | ${theme.label} | ${vp.key}', (tester) async {
            final errors = await collectErrors(() => _playMultiplayer(tester,
                seats: seats, theme: theme, size: vp.value,
                opponentPhotos: List.generate(seats - 1, (i) => i.isEven ? 'male_0${i + 1}' : 'female_0${i + 1}'),
                playTurns: true));
            expect(errors.toSet().toList(), isEmpty, reason: 'layout/runtime errors');
          });
        }
      }
    }
  });
}

/// Seats [seats] players (me + opponents), starts a mock multiplayer match,
/// renders the table, optionally plays two full rotations, then finishes the
/// match by having every opponent drop.
Future<void> _playMultiplayer(
  WidgetTester tester, {
  required int seats,
  required RummyTableTheme theme,
  required Size size,
  required List<String> opponentPhotos,
  required bool playTurns,
}) async {
  setViewport(tester, size);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final service = MultiplayerService();
  const me = MultiplayerUser(uid: 'qa-host', displayName: 'QA Host', photoURL: 'female_02');
  final container = ProviderContainer(overrides: [authProvider.overrideWith((_) => _SignedIn(me))]);
  await container.read(tableThemeProvider.notifier).select(theme);

  final lobby = await service.createTable(user: me, tableName: 'QA $seats', maxPlayers: seats, turnTimerSeconds: 0);
  final opponents = <String>[];
  for (var seat = 1; seat < seats; seat++) {
    final uid = 'qa-p$seat';
    opponents.add(uid);
    await service.joinTable(
      user: MultiplayerUser(uid: uid, displayName: 'Player $seat', photoURL: opponentPhotos[seat - 1]),
      roomCode: lobby['roomCode']!,
    );
  }
  final id = await service.startGame(lobby['tableId']!);
  addTearDown(() => service.cleanupGame(id));
  addTearDown(() => service.cleanupTable(lobby['tableId']!));

  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(home: MultiplayerTableScreen(gameId: id)),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();

  expect(tester.widget<MultiplayerTableBackground>(find.byType(MultiplayerTableBackground)).maxPlayers, seats);
  expect(tester.widget<MultiplayerTableBackground>(find.byType(MultiplayerTableBackground)).theme, theme);
  expect(tester.widget<MultiplayerOpponentsLayer>(find.byType(MultiplayerOpponentsLayer)).opponents,
      hasLength(seats - 1));
  final dealt = container.read(multiplayerGameProvider).gameState!;
  expect(dealt.myHand, hasLength(13));
  expect(dealt.players.map((p) => p.seatIndex).toSet(), hasLength(seats), reason: 'distinct seats');
  expect(find.text('Sort Hand'), findsWidgets, reason: 'Sort Hand button');

  final notifier = container.read(multiplayerGameProvider.notifier);
  if (playTurns) {
    for (var rotation = 0; rotation < 2; rotation++) {
      for (var guard = 0; guard < seats; guard++) {
        final g = service.getMockGame(id)!;
        if (g.status != 'IN_PROGRESS') break;
        final uid = g.currentTurnPlayerId;
        if (uid == me.uid) {
          await notifier.drawFromClosed();
          await tester.pump(const Duration(milliseconds: 200));
          final hand = container.read(multiplayerGameProvider).cardGroups.expand((x) => x.cards).toList();
          expect(hand, hasLength(14), reason: 'my hand after draw');
          expect(ints(hand).toSet(), hasLength(14), reason: 'no duplicate in my hand');
          await notifier.discardCard(hand.last);
        } else {
          final drawn = await service.drawFromClosed(gameId: id, myUid: uid);
          await service.discardCard(gameId: id, myUid: uid, card: drawn);
        }
        await tester.pump(const Duration(milliseconds: 250));
        final after = service.getMockGame(id)!;
        expect(after.currentTurnPlayerId, isNot(uid), reason: 'turn advanced after $uid');
        for (final p in after.players) {
          expect(p.cardCount, 13, reason: '${p.uid} holds 13 between turns');
        }
      }
    }
    final mine = container.read(multiplayerGameProvider).cardGroups.expand((x) => x.cards).toList();
    expect(mine, hasLength(13));
  }

  // Every opponent drops when it is their turn; I draw+discard on mine.
  for (var guard = 0; guard < seats * 3; guard++) {
    final g = service.getMockGame(id)!;
    if (g.status == 'COMPLETED') break;
    final uid = g.currentTurnPlayerId;
    if (uid == me.uid) {
      await notifier.drawFromClosed();
      await tester.pump(const Duration(milliseconds: 200));
      final hand = container.read(multiplayerGameProvider).cardGroups.expand((x) => x.cards).toList();
      await notifier.discardCard(hand.last);
    } else {
      await service.dropGame(gameId: id, myUid: uid);
    }
    await tester.pump(const Duration(milliseconds: 250));
  }
  await tester.pump(const Duration(milliseconds: 400));
  final done = container.read(multiplayerGameProvider).gameState!;
  expect(done.status, 'COMPLETED');
  expect(done.winnerPlayerId, me.uid);
  expect(done.finalResults, hasLength(seats));
  expect(find.text('VICTORY!'), findsOneWidget);

  await tester.pumpWidget(const SizedBox());
  container.dispose();
  service.cleanupGame(id);
  service.cleanupTable(lobby['tableId']!);
  await tester.pump(const Duration(seconds: 10));
}
