import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/auth/models/multiplayer_user.dart';
import 'package:maya_ai_rummy_mobile/features/auth/providers/auth_provider.dart';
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

class _SignedIn extends StateNotifier<MultiplayerUser?>
    implements AuthNotifier {
  _SignedIn(super.state);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
      'Classic Felt has a distinct bundled asset for Maya and each seating layout',
      () async {
    final assets = [
      for (final mobileLandscape in [false, true]) ...[
        RummyTableTheme.classicFelt.backdrop(mobileLandscape: mobileLandscape),
        for (var seats = 2; seats <= 6; seats++)
          RummyTableTheme.classicFelt
              .backdrop(players: seats, mobileLandscape: mobileLandscape),
      ],
    ];
    expect(assets.toSet(), hasLength(12));
    for (final asset in assets) {
      expect((await rootBundle.load(asset)).lengthInBytes, greaterThan(20000));
    }
  });

  testWidgets('Maya can change theme mid-turn and the last choice is restored',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: GameTableScreen()),
    ));
    await tester.pump();
    final game = container.read(gameTableProvider.notifier);
    game.drawFromClosedDeck();
    game.cancelTurnTimer();
    await tester.pump(const Duration(milliseconds: 300));
    final before = container.read(gameTableProvider).gameState;

    await tester.tap(find.byTooltip('Table theme'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('Royal Hall'), findsOneWidget);
    await tester.tap(find.text('Classic Felt'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(
        tester
            .widget<GameTableBackground>(find.byType(GameTableBackground))
            .theme,
        RummyTableTheme.classicFelt);
    expect(container.read(gameTableProvider).gameState, same(before));

    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    reopened.read(tableThemeProvider);
    await tester.pump();
    expect(reopened.read(tableThemeProvider), RummyTableTheme.classicFelt);
    game.cancelTurnTimer();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'consecutive 2–6 player games load the right art, seats and private hand',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = MultiplayerService();
    const me = MultiplayerUser(
        uid: 'theme-test-host',
        displayName: 'Table host',
        photoURL: 'female_01');
    final container = ProviderContainer(
        overrides: [authProvider.overrideWith((_) => _SignedIn(me))]);
    final route = ValueNotifier<String?>(null);
    addTearDown(route.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
          home: ValueListenableBuilder(
        valueListenable: route,
        builder: (_, id, __) =>
            id == null ? const SizedBox() : MultiplayerTableScreen(gameId: id),
      )),
    ));
    await container
        .read(tableThemeProvider.notifier)
        .select(RummyTableTheme.classicFelt);

    const sizes = [
      Size(390, 844),
      Size(740, 300),
      Size(872, 392),
      Size(1100, 700),
      Size(1754, 896)
    ];
    for (var seats = 2; seats <= 6; seats++) {
      tester.view.physicalSize = sizes[seats - 2];
      final lobby = await service.createTable(
        user: me,
        tableName: 'Practice $seats',
        maxPlayers: seats,
        turnTimerSeconds: 0,
      );
      for (var seat = 1; seat < seats; seat++) {
        await service.joinTable(
          user: MultiplayerUser(
              uid: 'theme-test-$seats-$seat',
              displayName: 'Player $seat',
              photoURL: 'male_01'),
          roomCode: lobby['roomCode']!,
        );
      }
      final id = await service.startGame(lobby['tableId']!);
      addTearDown(() => service.cleanupGame(id));
      addTearDown(() => service.cleanupTable(lobby['tableId']!));
      route.value = id;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 380));
      await tester.pump();

      final background = tester.widget<MultiplayerTableBackground>(
          find.byType(MultiplayerTableBackground));
      expect(background.maxPlayers, seats);
      expect(background.theme, RummyTableTheme.classicFelt);
      expect(
          tester
              .widget<MultiplayerOpponentsLayer>(
                  find.byType(MultiplayerOpponentsLayer))
              .opponents,
          hasLength(seats - 1));
      final notifier = container.read(multiplayerGameProvider.notifier);
      final dealt = container.read(multiplayerGameProvider);
      expect(dealt.gameState?.gameId, id);
      expect(dealt.gameState?.myHand, hasLength(13));
      expect(dealt.selectedCards, isEmpty);
      expect(dealt.finishCard, isNull);

      if (seats == 2) {
        await tester.tap(find.byTooltip('Game menu'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        await tester.tap(find.text('Live Scoreboard'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        expect(find.text('TABLE SCOREBOARD'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
      }

      final openCard = dealt.gameState?.openPile.last;
      if (seats == 3) {
        await notifier.drawFromOpen();
      } else {
        await notifier.drawFromClosed();
      }
      await tester.pump();
      final drawn = container
          .read(multiplayerGameProvider)
          .cardGroups
          .expand((group) => group.cards)
          .toList();
      expect(drawn.toSet(), hasLength(14));
      if (seats == 3) {
        final turn = container.read(multiplayerGameProvider).gameState;
        expect(turn?.cardDrawnFromOpenThisTurn, openCard);
        expect(turn?.openPile, isEmpty);
        expect(turn?.myHand, hasLength(14));
        await notifier.discardCard(openCard!);
        expect(container.read(multiplayerGameProvider).gameState?.myHand,
            hasLength(14));
        await tester.tap(find.text('MENU'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        await tester.tap(find.text('Table theme'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        await tester.tap(find.text('Royal Hall'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        expect(
          tester
              .widget<MultiplayerTableBackground>(
                  find.byType(MultiplayerTableBackground))
              .theme,
          RummyTableTheme.royalHall,
        );
        expect(container.read(multiplayerGameProvider).gameState?.myHand,
            hasLength(14));
        await container
            .read(tableThemeProvider.notifier)
            .select(RummyTableTheme.classicFelt);
      }
      await notifier.discardCard(seats == 3
          ? drawn.firstWhere((card) => card != openCard)
          : drawn.last);
      await tester.pump(const Duration(milliseconds: 360));
      final after = container.read(multiplayerGameProvider);
      expect(after.cardGroups.expand((group) => group.cards).toSet(),
          hasLength(13));
      expect(after.gameState?.isMyTurn(me.uid), isFalse);

      for (var remaining = seats - 1; remaining > 0; remaining--) {
        final turn = service.getMockGame(id)!;
        await service.dropGame(gameId: id, myUid: turn.currentTurnPlayerId);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final completed = container.read(multiplayerGameProvider).gameState!;
      expect(completed.status, 'COMPLETED');
      expect(completed.winnerPlayerId, me.uid);
      expect(completed.finalResults, hasLength(seats));
      expect(find.text('VICTORY!'), findsOneWidget);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
    }
    await tester.pumpWidget(const SizedBox());
    container.dispose();
    await tester.pump();
  });
}
