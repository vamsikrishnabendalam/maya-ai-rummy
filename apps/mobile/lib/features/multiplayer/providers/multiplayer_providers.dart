import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:game_engine/game_engine.dart';
import '../models/table_models.dart';
import '../services/multiplayer_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../game/models/card_group.dart';
import '../../game/providers/game_ui_provider.dart';
import '../../home/services/player_preferences_storage.dart';

final multiplayerServiceProvider = Provider<MultiplayerService>((ref) => MultiplayerService());

// --------------- Network Resilience & Status Provider ---------------

class NetworkStatus {
  final int pingMs;
  final bool isOffline;
  final int pendingActions;

  const NetworkStatus({
    this.pingMs = 32,
    this.isOffline = false,
    this.pendingActions = 0,
  });

  bool get isDegraded => !isOffline && (pingMs >= 150 || pendingActions > 0);
  bool get isDisconnected => isOffline || pingMs >= 600;
}

final networkStatusProvider = StreamProvider.autoDispose<NetworkStatus>((ref) {
  final service = ref.watch(multiplayerServiceProvider);
  final controller = StreamController<NetworkStatus>();

  void emit() {
    if (!controller.isClosed) {
      controller.add(NetworkStatus(
        pingMs: service.lastPingMs,
        isOffline: service.isOffline,
        pendingActions: service.actionQueue.pendingCount,
      ));
    }
  }

  final timer = Timer.periodic(const Duration(seconds: 1), (_) => emit());
  service.pingNotifier.addListener(emit);
  service.offlineNotifier.addListener(emit);
  emit();

  ref.onDispose(() {
    timer.cancel();
    service.pingNotifier.removeListener(emit);
    service.offlineNotifier.removeListener(emit);
    controller.close();
  });

  return controller.stream;
});

// --------------- Lobby State Notifier ---------------

class MultiplayerLobbyNotifier extends StateNotifier<AsyncValue<TableLobby?>> {
  final MultiplayerService _service;
  final Ref _ref;
  StreamSubscription<TableLobby>? _sub;

  MultiplayerLobbyNotifier(this._service, this._ref) : super(const AsyncValue.data(null));

  Future<Map<String, String>> createTable({
    required String tableName,
    required int maxPlayers,
    String? password,
    String gameMode = 'Points Rummy',
    int turnTimerSeconds = 30,
    int firstDropPenalty = 20,
    int middleDropPenalty = 40,
    int maxPenalty = 80,
    String entryType = 'FREE',
    int entryCoins = 0,
    String jokerMode = 'OPEN',
  }) async {
    final user = _ref.read(authProvider);
    if (user == null) throw Exception('Must be signed in to create a table.');

    state = const AsyncValue.loading();
    try {
      final res = await _service.createTable(
        user: user,
        tableName: tableName,
        maxPlayers: maxPlayers,
        password: password,
        gameMode: gameMode,
        turnTimerSeconds: turnTimerSeconds,
        firstDropPenalty: firstDropPenalty,
        middleDropPenalty: middleDropPenalty,
        maxPenalty: maxPenalty,
        entryType: entryType,
        entryCoins: entryCoins,
        jokerMode: jokerMode,
      );
      watchTable(res['tableId']!);
      return res;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> joinTable({
    required String roomCode,
    String? password,
  }) async {
    final user = _ref.read(authProvider);
    if (user == null) throw Exception('Must be signed in to join a table.');

    state = const AsyncValue.loading();
    try {
      final res = await _service.joinTable(
        user: user,
        roomCode: roomCode,
        password: password,
      );
      watchTable(res['tableId'] as String);
      return res;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      rethrow;
    }
  }

  void watchTable(String tableId) {
    _sub?.cancel();
    _sub = _service.watchTable(tableId).listen(
      (lobby) {
        state = AsyncValue.data(lobby);
      },
      onError: (err, st) {
        state = AsyncValue.error(err, st);
      },
    );
  }

  Future<void> leaveTable() async {
    final lobby = state.value;
    final user = _ref.read(authProvider);
    if (lobby != null && user != null) {
      await _service.leaveTable(lobby.tableId, user.uid);
    }
    _sub?.cancel();
    _sub = null;
    state = const AsyncValue.data(null);
  }

  Future<String> startGame() async {
    final lobby = state.value;
    if (lobby == null) throw Exception('No active table lobby');
    final gameId = await _service.startGame(lobby.tableId);
    return gameId;
  }

  Future<void> kickPlayer(String targetUid) async {
    final lobby = state.value;
    final user = _ref.read(authProvider);
    if (lobby != null && user != null) {
      await _service.kickPlayerFromTable(
        tableId: lobby.tableId,
        hostUid: user.uid,
        targetUid: targetUid,
      );
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}

final multiplayerLobbyProvider = StateNotifierProvider<MultiplayerLobbyNotifier, AsyncValue<TableLobby?>>((ref) {
  return MultiplayerLobbyNotifier(ref.watch(multiplayerServiceProvider), ref);
});

// --------------- Game Table State Notifier ---------------

class MultiplayerGameTableState {
  final MultiplayerGameState? gameState;
  final List<CardGroup> cardGroups;
  final Card? selectedCard;
  final Set<Card> selectedCards;
  final bool hasDrawnThisTurn;
  final bool isSubmitting;
  final bool isHandLocked;
  final int currentScore;
  final String? statusMessage;
  final Card? finishCard;

  const MultiplayerGameTableState({
    this.gameState,
    this.cardGroups = const [],
    this.selectedCard,
    this.selectedCards = const {},
    this.hasDrawnThisTurn = false,
    this.isSubmitting = false,
    this.isHandLocked = false,
    this.currentScore = 0,
    this.statusMessage,
    this.finishCard,
  });

  MultiplayerGameTableState copyWith({
    MultiplayerGameState? gameState,
    List<CardGroup>? cardGroups,
    Card? selectedCard,
    bool clearSelectedCard = false,
    Set<Card>? selectedCards,
    bool? hasDrawnThisTurn,
    bool? isSubmitting,
    bool? isHandLocked,
    int? currentScore,
    String? statusMessage,
    bool clearStatusMessage = false,
    Card? finishCard,
    bool clearFinishCard = false,
  }) {
    return MultiplayerGameTableState(
      gameState: gameState ?? this.gameState,
      cardGroups: cardGroups ?? this.cardGroups,
      selectedCard: clearSelectedCard ? null : (selectedCard ?? this.selectedCard),
      selectedCards: clearSelectedCard ? const {} : (selectedCards ?? this.selectedCards),
      hasDrawnThisTurn: hasDrawnThisTurn ?? this.hasDrawnThisTurn,
      isSubmitting: isSubmitting ?? this.isSubmitting,
      isHandLocked: isHandLocked ?? this.isHandLocked,
      currentScore: currentScore ?? this.currentScore,
      statusMessage: clearStatusMessage ? null : (statusMessage ?? this.statusMessage),
      finishCard: clearFinishCard ? null : (finishCard ?? this.finishCard),
    );
  }
}

class MultiplayerGameNotifier extends StateNotifier<MultiplayerGameTableState> {
  final MultiplayerService _service;
  final Ref _ref;
  final PreferencesStorage _storage = createPreferencesStorage();
  StreamSubscription<MultiplayerGameState>? _sub;
  int _subscriptionGeneration = 0;
  String? _watchedUid;
  int _groupIdCounter = 0;
  bool _hasTriggeredInitialDeal = false;

  final Set<int> _discardedCardIntsThisRound = {};

  bool _isOpeningClosedJoker = false;

  /// (gameId:round) keys for which the snapshot listener already auto-requested
  /// openClosedJoker. Auto-open is attempted at most once per deal so a server
  /// rejection cannot turn into a retry on every snapshot.
  final Set<String> _autoJokerOpenAttempts = {};

  /// Joker card of the secret-joker reveal triggered by THIS multiplayer flow.
  /// The table only shows the shared gameUIProvider reveal overlay when it matches,
  /// so a stale Maya single-player reveal never leaks onto the multiplayer table.
  Card? _pendingJokerReveal;
  Card? get pendingJokerReveal => _pendingJokerReveal;

  bool _isSubmittingFinalHand = false;

  /// True while an openClosedJoker request is in flight (kept separate from isSubmitting).
  bool get isOpeningClosedJoker => _isOpeningClosedJoker;

  MultiplayerGameNotifier(this._service, this._ref) : super(const MultiplayerGameTableState());

  bool get hasFirstLife {
    final allCards = state.cardGroups.expand((g) => g.cards).toList();
    return state.cardGroups.any((g) => g.type == CardGroupType.pureSequence) ||
        SequenceValidator.hasPureSequenceInHand(allCards);
  }

  bool get hasSecondLife {
    final pureCount = state.cardGroups.where((g) => g.type == CardGroupType.pureSequence).length;
    final impureCount = state.cardGroups.where((g) => g.type == CardGroupType.impureSequence).length;
    return pureCount >= 1 && (pureCount + impureCount) >= 2;
  }

  void _persistGroups(String gameId, String uid, List<CardGroup> groups, [int? round]) {
    try {
      final r = round ?? state.gameState?.currentRound ?? 1;
      final jsonList = groups.map((g) => g.toJson()).toList();
      _storage.setString('saved_groups_${gameId}_${uid}_r$r', jsonEncode(jsonList));
      _storage.setBool('dealt_${gameId}_${uid}_r$r', true);
    } catch (e) {
      debugPrint('[MultiplayerNotifier] Persisting groups error: $e');
    }
  }

  List<CardGroup>? _loadSavedGroups(String gameId, String uid, [int? round]) {
    try {
      final r = round ?? state.gameState?.currentRound ?? 1;
      final raw = _storage.getString('saved_groups_${gameId}_${uid}_r$r');
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw) as List<dynamic>;
        return decoded
            .map((item) => CardGroup.fromJson(item as Map<String, dynamic>))
            .toList();
      }
    } catch (e) {
      debugPrint('[MultiplayerNotifier] Loading saved groups error: $e');
    }
    return null;
  }

  void watchGame(String gameId) {
    final user = _ref.read(authProvider);
    if (user == null) return;

    _sub?.cancel();
    final generation = ++_subscriptionGeneration;

    // Only reset state if switching to a DIFFERENT game to preserve cards when returning to tab
    if (state.gameState?.gameId != gameId || _watchedUid != user.uid) {
      final alreadyDealt = _storage.getBool('dealt_${gameId}_${user.uid}') ?? false;
      _hasTriggeredInitialDeal = alreadyDealt;
      state = const MultiplayerGameTableState();
      _discardedCardIntsThisRound.clear();
      _ref.read(gameUIProvider.notifier).resetUI();
    }
    _watchedUid = user.uid;

    _sub = _service.watchGame(gameId, user.uid).listen((g) {
      if (!mounted || generation != _subscriptionGeneration || _ref.read(authProvider)?.uid != user.uid) return;
      final prevGame = state.gameState;
      final isNewRound = prevGame != null && g.currentRound > prevGame.currentRound;

      List<CardGroup> groups = state.cardGroups;
      if (isNewRound) {
        // Clear cached groups from previous round so fresh 13 cards are clean-dealt
        _storage.setString('saved_groups_${gameId}_${user.uid}_r${prevGame.currentRound}', '');
        _storage.setBool('dealt_${gameId}_${user.uid}_r${prevGame.currentRound}', false);
        _storage.setString('saved_groups_${gameId}_${user.uid}_r${g.currentRound}', '');
        _storage.setBool('dealt_${gameId}_${user.uid}_r${g.currentRound}', false);
        _hasTriggeredInitialDeal = false;
        groups = [];

        _discardedCardIntsThisRound.clear();
        state = state.copyWith(
          clearFinishCard: true, clearSelectedCard: true,
          isHandLocked: false, isSubmitting: false,
        );

      }

      final effectiveJoker = g.effectiveJokerForPlayer(user.uid);
      if (!_service.isOnline && g.isMyTurn(user.uid) && g.isDiscardPhase && g.myHand.length == 14) {
        _discardedCardIntsThisRound.removeAll(g.myHand.map((card) => card.toInt()));
      }

      // Section 7: Authoritative Hand State Synchronization (localHand = serverHand)
      // When 13 cards first arrive on initial deal or on page reload / tab shift:
      if (groups.isEmpty && g.myHand.isNotEmpty) {
        final saved = isNewRound ? null : _loadSavedGroups(gameId, user.uid, g.currentRound);
        if (saved != null && saved.isNotEmpty) {
          _hasTriggeredInitialDeal = true;
          _storage.setBool('dealt_${gameId}_${user.uid}_r${g.currentRound}', true);
          groups = _syncGroupsWithHand(saved, g.myHand, effectiveJoker);
        } else {
          final partition = HandPartitioner.findBestPartition(g.myHand, effectiveJoker);
          groups = [];
          for (final grp in partition.groups) {
            if (grp.cards.isNotEmpty) {
              final type = _detectGroupType(grp.cards, effectiveJoker);
              groups.add(CardGroup(
                id: 'grp_${_groupIdCounter++}',
                type: type,
                cards: List<Card>.from(grp.cards),
                isValid: type != CardGroupType.deadwood,
              ));
            }
          }
          final alreadyDealt = _storage.getBool('dealt_${gameId}_${user.uid}_r${g.currentRound}') ?? false;
          if (!_hasTriggeredInitialDeal && !alreadyDealt) {
            _hasTriggeredInitialDeal = true;
            _storage.setBool('dealt_${gameId}_${user.uid}_r${g.currentRound}', true);
            _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.dealing);
          } else {
            _hasTriggeredInitialDeal = true;
          }
        }
        _persistGroups(gameId, user.uid, groups, g.currentRound);
      } else if (groups.isNotEmpty && (g.myHand.isNotEmpty || _service.isOnline)) {
        groups = _syncGroupsWithHand(groups, g.myHand, effectiveJoker);
        _persistGroups(gameId, user.uid, groups, g.currentRound);
      }

      _revalidateGroups(groups, effectiveJoker);
      final score = _recalculateScore(groups, effectiveJoker);

      final totalCardsCount = groups.expand((grp) => grp.cards).length;
      final has14Cards = totalCardsCount >= 14 || g.myHand.length >= 14;

      // Invariant Reconciliation: if player holds >= 14 cards, but game is in DRAW_PHASE or not player's turn,
      // auto-trim excess card(s) from local groups to resolve 14-card deadlock upon reconnect.
      if (!_service.isOnline && has14Cards && (g.phase == 'DRAW_PHASE' || !g.isMyTurn(user.uid))) {
        final all = groups.expand((g) => g.cards).toList();
        if (all.length > 13) {
          final surplus = all.sublist(13);
          for (final extraCard in surplus) {
            groups = _removeCardFromGroups(groups, extraCard);
          }
          _revalidateGroups(groups, effectiveJoker);
          _persistGroups(gameId, user.uid, groups, g.currentRound);
        }
      }

      final currentHandCards = groups.expand((grp) => grp.cards).toList();
      final has14CardsNow = currentHandCards.length >= 14;

      final effectivePhase = (has14CardsNow && g.isMyTurn(user.uid) && g.phase != 'DRAW_PHASE') ? 'DISCARD_PHASE' : g.phase;
      final normalizedGame = g.copyWith(
        phase: effectivePhase,
        myHand: currentHandCards.isNotEmpty ? currentHandCards : g.myHand,
      );

      final stillHeld = currentHandCards.toSet();
      final selectedCards = state.selectedCards.intersection(stillHeld);
      final selected = stillHeld.contains(state.selectedCard)
          ? state.selectedCard
          : selectedCards.lastOrNull;

      state = state.copyWith(
        gameState: normalizedGame,
        cardGroups: groups,
        currentScore: score,
        selectedCard: selected,
        selectedCards: selectedCards,
        clearSelectedCard: selected == null,
        clearStatusMessage: prevGame == null || isNewRound || g.turnNumber != prevGame.turnNumber,
        hasDrawnThisTurn: (has14CardsNow || normalizedGame.isDiscardPhase) && normalizedGame.isMyTurn(user.uid),
      );

      if (_service.isOnline && g.isClosedJoker && g.openJoker != null &&
          prevGame != null && !prevGame.hasPlayerOpenedJoker(user.uid) &&
          g.hasPlayerOpenedJoker(user.uid)) {
        _triggerJokerReveal(g.openJoker!);
      }

      // Auto-unlock Closed Joker ONLY if dealt hand already contains a Pure Sequence (Life) on deal (13 cards, before any draw)
      if (g.isClosedJoker && !g.openedJokerPlayerUids.contains(user.uid) && groups.isNotEmpty) {
        final allCards = groups.expand((grp) => grp.cards).toList();
        if (allCards.length == 13 &&
            g.myHand.length == 13 &&
            !has14Cards &&
            !state.hasDrawnThisTurn &&
            !normalizedGame.isDiscardPhase &&
            !g.isRoundOver &&
            !g.isDeclaring &&
            g.status == 'IN_PROGRESS') {
          final attemptKey = '${g.gameId}:${g.currentRound}';
          if (!_autoJokerOpenAttempts.contains(attemptKey) &&
              SequenceValidator.hasPureSequenceInHand(allCards)) {
            _autoJokerOpenAttempts.add(attemptKey);
            unawaited(openClosedJoker());
          }
        }
      }
    }, onError: (Object error) {
      if (mounted && generation == _subscriptionGeneration) {
        state = const MultiplayerGameTableState().copyWith(statusMessage: error.toString());
      }
    });
  }

  // Card selection: toggles selectedCards for grouping, single card active for discard
  void selectCard(Card card) {
    if (state.isHandLocked) return;

    final updated = Set<Card>.from(state.selectedCards);
    if (updated.contains(card)) {
      updated.remove(card);
    } else {
      updated.add(card);
    }
    final single = updated.isNotEmpty ? updated.last : null;
    state = state.copyWith(
      selectedCards: updated,
      selectedCard: single,
      clearSelectedCard: single == null,
    );
  }

  // Toggle multi-selection (for grouping multiple cards)
  void toggleCardSelection(Card card) {
    if (state.isHandLocked) return;
    final updated = Set<Card>.from(state.selectedCards);
    if (updated.contains(card)) {
      updated.remove(card);
    } else {
      updated.add(card);
    }
    final single = updated.isNotEmpty ? updated.last : null;
    state = state.copyWith(
      selectedCards: updated,
      selectedCard: single,
      clearSelectedCard: single == null,
    );
  }

  void clearSelection() {
    state = state.copyWith(clearSelectedCard: true, selectedCards: const {});
  }

  Card? get _effectiveWildJoker {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null) return null;
    return game.effectiveJokerForPlayer(user.uid);
  }

  /// Reveals closed joker to current player when they form Life (Pure Sequence)
  Future<void> openClosedJoker() async {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null) return;
    if (!game.isClosedJoker) return;
    if (game.openedJokerPlayerUids.contains(user.uid)) return;

    // Rummy Rule: Closed Joker cannot be viewed during turn while holding 14 cards before discard
    final totalCards = _allCards().length;
    if (totalCards > 13 || state.hasDrawnThisTurn) {
      debugPrint('[openClosedJoker] Blocked: Cannot unlock Closed Joker while holding 14 cards before discarding.');
      return;
    }

    if (_isOpeningClosedJoker) return;
    _isOpeningClosedJoker = true;

    // Deliberately does NOT touch isSubmitting: this request is often fired
    // automatically from the snapshot listener and must neither block the user's
    // draw/discard nor clear the isSubmitting flag owned by another request.
    try {
      await _service.openClosedJoker(gameId: game.gameId, myUid: user.uid, expectedRound: game.currentRound);
      if (!_sameDeal(game)) return;
      if (_service.isOnline) return;
      final updatedOpened = [...game.openedJokerPlayerUids, user.uid];
      final currentCardsCount = _allCards().length;
      final effectivePhase = (currentCardsCount >= 14 || state.hasDrawnThisTurn)
          ? 'DISCARD_PHASE'
          : game.phase;
      final updatedGame = game.copyWith(
        openedJokerPlayerUids: updatedOpened,
        phase: effectivePhase,
      );
      final updatedGroups = List<CardGroup>.from(state.cardGroups);
      _revalidateGroups(updatedGroups, updatedGame.openJoker);
      final score = _recalculateScore(updatedGroups, updatedGame.openJoker);

      state = state.copyWith(
        gameState: updatedGame,
        cardGroups: updatedGroups,
        currentScore: score,
        hasDrawnThisTurn: (currentCardsCount >= 14 || effectivePhase == 'DISCARD_PHASE') && game.isMyTurn(user.uid),
      );

      // Trigger royal reveal animation (matches Maya AI single player)
      if (updatedGame.openJoker != null) {
        _triggerJokerReveal(updatedGame.openJoker!);
      }
    } catch (e) {
      if (_sameDeal(game)) state = state.copyWith(statusMessage: e.toString());
    } finally {
      _isOpeningClosedJoker = false;
    }
  }

  void _triggerJokerReveal(Card joker) {
    _pendingJokerReveal = joker;
    _ref.read(gameUIProvider.notifier).triggerSecretJokerReveal(joker);
  }

  /// Dismisses a multiplayer-triggered secret joker reveal overlay.
  void dismissJokerReveal() {
    _pendingJokerReveal = null;
    _ref.read(gameUIProvider.notifier).dismissSecretJokerReveal();
  }

  /// Stops listening to the Firestore game/hand snapshots (e.g. when the table
  /// screen is disposed). In-flight snapshot callbacks are ignored via the
  /// generation bump. Cached state is kept so re-entering the table is seamless.
  void stopWatching() {
    _sub?.cancel();
    _sub = null;
    _subscriptionGeneration++;
  }

  bool _sameDeal(MultiplayerGameState game) => mounted &&
      (_watchedUid == null || _ref.read(authProvider)?.uid == _watchedUid) &&
      state.gameState?.gameId == game.gameId &&
      state.gameState?.currentRound == game.currentRound;

  Future<void> drawFromClosed() => _drawCard(fromOpen: false);

  Future<void> drawFromOpen() => _drawCard(fromOpen: true);

  Future<void> _drawCard({required bool fromOpen}) async {
    final user = _ref.read(authProvider);
    final game = state.gameState;
    if (user == null || game == null || (fromOpen && game.openPile.isEmpty)) return;
    if (!game.isMyTurn(user.uid) || !game.isDrawPhase) return;
    if (_allCards().length >= 14 || state.isSubmitting) return;

    state = state.copyWith(isSubmitting: true);
    try {
      final draw = fromOpen ? _service.drawFromOpen : _service.drawFromClosed;
      final drawn = await draw(
        gameId: game.gameId,
        myUid: user.uid,
        expectedRound: game.currentRound,
        expectedTurnNumber: game.turnNumber,
      );

      if (!_sameDeal(game)) return;
      state = state.copyWith(isSubmitting: false, clearSelectedCard: true);
      if (state.gameState?.turnNumber == game.turnNumber) {
        _ref.read(gameUIProvider.notifier).triggerAction(
          fromOpen ? GameActionType.drewFromOpen : GameActionType.drewFromClosed,
          card: drawn,
        );
      }
    } catch (error) {
      if (_sameDeal(game)) {
        state = state.copyWith(isSubmitting: false, statusMessage: error.toString());
      }
    }
  }

  // Discard Card
  Future<void> discardSelectedCard() async {
    if (state.selectedCard == null || state.isSubmitting) return;
    final cardToDiscard = state.selectedCard!;
    final user = _ref.read(authProvider);
    final game = state.gameState;
    if (user == null || game == null) return;
    if (state.isHandLocked || game.isCompleted || game.isGameOver || game.isDeclaring || game.isRoundOver) return;

    // Turn guard: must be player's turn to discard
    if (!game.isMyTurn(user.uid)) {
      state = state.copyWith(statusMessage: 'Not your turn to discard!');
      return;
    }

    // Phase / Hand size guard: player must draw before discarding (unless holding 14 cards)
    final allCardsCount = _allCards().length;
    if (!state.hasDrawnThisTurn && !game.isDiscardPhase && allCardsCount < 14) {
      state = state.copyWith(
        statusMessage: 'You must draw a card before discarding!',
      );
      return;
    }

    // Check Indian Rummy Rule: cannot discard open-drawn card
    if (game.cardDrawnFromOpenThisTurn != null && game.cardDrawnFromOpenThisTurn == cardToDiscard) {
      state = state.copyWith(
        statusMessage: 'Indian Rummy Rule: You cannot discard the card drawn from the open pile in the same turn!',
      );
      return;
    }

    state = state.copyWith(isSubmitting: true, clearStatusMessage: true);
    final previousGroups = state.cardGroups;
    final previousScore = state.currentScore;
    final previouslyDrawn = state.hasDrawnThisTurn;
    try {
      if (_service.isOnline) {
        await _service.discardCard(gameId: game.gameId, myUid: user.uid,
          card: cardToDiscard, expectedRound: game.currentRound, expectedTurnNumber: game.turnNumber);
        if (_sameDeal(game)) {
          state = state.copyWith(isSubmitting: false, clearSelectedCard: true);
          _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.discarded, card: cardToDiscard);
        }
        return;
      }
      _discardedCardIntsThisRound.add(cardToDiscard.toInt());

      final updated = _removeCardFromGroups(state.cardGroups, cardToDiscard);
      _clearDrawnTags(updated);
      _revalidateGroups(updated, _effectiveWildJoker);
      final score = _recalculateScore(updated, _effectiveWildJoker);
      _persistGroups(game.gameId, user.uid, updated);

      state = state.copyWith(
        cardGroups: updated,
        currentScore: score,
        hasDrawnThisTurn: false,
        clearSelectedCard: true,
        isSubmitting: true,
      );

      _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.discarded, card: cardToDiscard);

      await _service.discardCard(
        gameId: game.gameId,
        myUid: user.uid,
        card: cardToDiscard,
        expectedRound: game.currentRound,
        expectedTurnNumber: game.turnNumber,
      );
      if (!_sameDeal(game)) return;
      state = state.copyWith(isSubmitting: false);

      // Auto-unlock Closed Joker if pure sequence (Life) is formed after discarding
      if (game.isClosedJoker && !game.openedJokerPlayerUids.contains(user.uid)) {
        final remainingHand = updated.expand((g) => g.cards).toList();
        if (SequenceValidator.hasPureSequenceInHand(remainingHand)) {
          await openClosedJoker();
        }
      }
    } catch (e) {
      if (!_sameDeal(game)) return;
      if (_service.isOnline) {
        state = state.copyWith(isSubmitting: false, statusMessage: e.toString());
        return;
      }
      // Re-persist previousGroups to local storage so client hand never stays corrupted at 12 cards!
      _discardedCardIntsThisRound.remove(cardToDiscard.toInt());
      _persistGroups(game.gameId, user.uid, previousGroups);
      state = state.copyWith(
        cardGroups: previousGroups,
        currentScore: previousScore,
        hasDrawnThisTurn: previouslyDrawn,
        isSubmitting: false,
        statusMessage: e.toString().replaceAll('Exception: ', ''),
      );
    }
  }

  // Discard specific card (supports direct drag & drop or tap)
  Future<void> discardCard(Card card) async {
    state = state.copyWith(selectedCard: card);
    await discardSelectedCard();
  }

  // Declare with specific finish card
  Future<Map<String, dynamic>?> declareWithCard(Card card) async {
    state = state.copyWith(selectedCard: card, selectedCards: {card}, finishCard: card);
    return await declareHand(finishCard: card);
  }

  // Sort Hand ascending alias
  void sortHandAscending() => autoSortHand();

  // Drop Hand / Round
  Future<void> dropGame() async {
    final user = _ref.read(authProvider);
    final game = state.gameState;
    if (user == null || game == null) return;
    if (!game.isMyTurn(user.uid) || !game.isDrawPhase || game.isDeclaring) return;
    if (state.isSubmitting) return;

    state = state.copyWith(isSubmitting: true, isHandLocked: true);
    try {
      await _service.dropGame(gameId: game.gameId, myUid: user.uid,
        expectedRound: game.currentRound, expectedTurnNumber: game.turnNumber);
      if (!_sameDeal(game)) return;
      final updatedGame = _service.getMockGame(game.gameId);
      state = state.copyWith(
        gameState: _service.isOnline ? state.gameState : (updatedGame ?? state.gameState),
        isSubmitting: false,
        isHandLocked: false,
        statusMessage: 'You have dropped from this round.',
      );
    } catch (e) {
      if (!_sameDeal(game)) return;
      state = state.copyWith(
        isSubmitting: false,
        isHandLocked: false,
        statusMessage: e.toString().replaceAll('Exception: ', ''),
      );
    }
  }

  /// Result returned by [declareHand] when the request was NOT sent because another
  /// request is in flight or the round is already being declared. Callers must not
  /// treat it as a successful declaration (check [isBusyDeclareResult]).
  static const Map<String, dynamic> declareBusyResult = {
    'skipped': true,
    'message': 'Please wait…',
  };

  static bool isBusyDeclareResult(Map<String, dynamic>? res) => res != null && res['skipped'] == true;

  // Declare Hand
  Future<Map<String, dynamic>?> declareHand({Card? finishCard}) async {
    final currentGame = state.gameState;
    if (state.isSubmitting || (currentGame != null && (currentGame.isDeclaring || currentGame.status == 'DECLARING' || currentGame.status == 'COMPLETED'))) {
      return declareBusyResult;
    }
    final allCards = _allCards();
    if (allCards.length < 13) {
      state = state.copyWith(statusMessage: 'Invalid card count: you only have ${allCards.length} cards.');
      return null;
    }

    Card discardCard;
    List<CardGroup> remainingGroups;

    final effectiveCard = finishCard ?? state.selectedCard;

    if (allCards.length >= 14) {
      if (effectiveCard == null) {
        state = state.copyWith(statusMessage: 'Please select exactly 1 card to discard for your declaration.');
        return null;
      }
      discardCard = effectiveCard;
      remainingGroups = _removeCardFromGroups(state.cardGroups, discardCard);
    } else {
      discardCard = effectiveCard ?? allCards.last;
      remainingGroups = state.cardGroups;
    }

    final groupCards = remainingGroups.map((g) => g.cards).toList();
    final remainingCount = groupCards.fold<int>(0, (sum, g) => sum + g.length);
    if (remainingCount != 13) {
      state = state.copyWith(
        statusMessage: 'Declared hand must have exactly 13 cards (currently has $remainingCount).',
      );
      return null;
    }

    final user = _ref.read(authProvider);
    final game = state.gameState;
    if (user == null || game == null) return null;

    state = state.copyWith(isSubmitting: true, isHandLocked: true, finishCard: discardCard);
    try {
      final res = await _service.declareGame(
        gameId: game.gameId,
        myUid: user.uid,
        discardCard: discardCard,
        groups: groupCards,
        expectedRound: game.currentRound,
        expectedTurnNumber: game.turnNumber,
      );
      if (!_sameDeal(game)) return res;
      if (_service.isOnline) {
        state = state.copyWith(isSubmitting: false, isHandLocked: false, statusMessage: res['message'] as String?);
        return res;
      }
      final updatedGame = _service.getMockGame(game.gameId);
      final bool isInvalid = res['isValid'] == false;
      state = state.copyWith(
        gameState: isInvalid
            ? (updatedGame ?? state.gameState)
            : (updatedGame ?? state.gameState?.copyWith(status: 'DECLARING', finishCard: discardCard)),
        cardGroups: remainingGroups,
        isSubmitting: false,
        isHandLocked: true,
        statusMessage: res['message'] as String?,
      );
      return res;
    } catch (e) {
      state = state.copyWith(isSubmitting: false, isHandLocked: false, statusMessage: e.toString());
      return null;
    }
  }

  // Opponent submits final hand during DECLARING phase to reduce penalty score
  Future<void> submitFinalHand() async {
    final user = _ref.read(authProvider);
    final game = state.gameState;
    if (user == null || game == null) return;
    // In-flight guard against double taps (separate flag so a concurrent
    // isSubmitting owner is never cleared by us).
    if (_isSubmittingFinalHand || game.submittedPlayerUids.contains(user.uid)) return;
    _isSubmittingFinalHand = true;

    state = state.copyWith(isSubmitting: true);
    try {
      final groupCards = state.cardGroups.map((g) => g.cards).toList();
      await _service.submitFinalHand(
        gameId: game.gameId,
        myUid: user.uid,
        groups: groupCards,
        expectedRound: game.currentRound,
      );
      if (!_sameDeal(game)) return;
      if (_service.isOnline) {
        state = state.copyWith(isSubmitting: false, isHandLocked: true);
        return;
      }
      final updatedSubmitted = [...game.submittedPlayerUids, user.uid];
      state = state.copyWith(
        gameState: game.copyWith(submittedPlayerUids: updatedSubmitted),
        isSubmitting: false,
        isHandLocked: true,
        statusMessage: 'Final hand submitted! Waiting for other players...',
      );
    } catch (e) {
      if (_sameDeal(game)) state = state.copyWith(isSubmitting: false, statusMessage: e.toString());
    } finally {
      _isSubmittingFinalHand = false;
    }
  }

  // Checks if declaration timeout occurred and triggers finalization
  Future<void> checkDeclarationTimeout() async {
    final game = state.gameState;
    if (game == null) return;
    await _runTimerAction(() => _service.checkDeclarationTimeout(game.gameId));
  }

  // --------------- Drag & Drop Hand Group Management ---------------

  void moveCardBetweenGroups(Card card, String fromGroupId, String toGroupId, int insertIndex) {
    if (state.isHandLocked) return;
    final groups = List<CardGroup>.from(state.cardGroups);

    // Remove from source group
    final fromIdx = groups.indexWhere((g) => g.id == fromGroupId);
    if (fromIdx < 0) return;
    final fromCards = List<Card>.from(groups[fromIdx].cards);
    fromCards.remove(card);
    groups[fromIdx] = groups[fromIdx].copyWith(cards: fromCards);

    // Add to target group
    final toIdx = groups.indexWhere((g) => g.id == toGroupId);
    if (toIdx < 0) return;
    final toCards = List<Card>.from(groups[toIdx].cards);
    final safeIndex = insertIndex.clamp(0, toCards.length);
    toCards.insert(safeIndex, card);
    groups[toIdx] = groups[toIdx].copyWith(cards: toCards);

    _cleanupEmptyGroups(groups);
    _revalidateGroups(groups, _effectiveWildJoker);
    final score = _recalculateScore(groups, _effectiveWildJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, groups);
    }

    state = state.copyWith(cardGroups: groups, currentScore: score);
  }

  void moveCardWithinGroup(String groupId, int oldIndex, int newIndex) {
    if (state.isHandLocked) return;
    final groups = List<CardGroup>.from(state.cardGroups);
    final idx = groups.indexWhere((g) => g.id == groupId);
    if (idx < 0) return;

    final cards = List<Card>.from(groups[idx].cards);
    if (oldIndex < 0 || oldIndex >= cards.length) return;

    final card = cards.removeAt(oldIndex);
    cards.insert(newIndex.clamp(0, cards.length), card);
    groups[idx] = groups[idx].copyWith(cards: cards);

    _revalidateGroups(groups, _effectiveWildJoker);
    final score = _recalculateScore(groups, _effectiveWildJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, groups);
    }

    state = state.copyWith(cardGroups: groups, currentScore: score);
  }

  void moveCardToNewGroup(Card card, String fromGroupId) {
    if (state.isHandLocked) return;
    final groups = List<CardGroup>.from(state.cardGroups);
    final fromIdx = groups.indexWhere((g) => g.id == fromGroupId);
    if (fromIdx >= 0) {
      final fromCards = List<Card>.from(groups[fromIdx].cards);
      fromCards.remove(card);
      groups[fromIdx] = groups[fromIdx].copyWith(cards: fromCards);
    }
    groups.add(CardGroup(
      id: 'grp_${_groupIdCounter++}',
      type: CardGroupType.deadwood,
      cards: [card],
      isValid: false,
    ));
    _cleanupEmptyGroups(groups);
    _revalidateGroups(groups, _effectiveWildJoker);
    final score = _recalculateScore(groups, _effectiveWildJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, groups);
    }

    state = state.copyWith(cardGroups: groups, currentScore: score);
  }

  void addNewGroup() {
    if (state.isHandLocked) return;
    final groups = List<CardGroup>.from(state.cardGroups);
    groups.add(CardGroup(
      id: 'grp_${_groupIdCounter++}',
      type: CardGroupType.deadwood,
      cards: [],
      isValid: false,
    ));
    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, groups);
    }
    state = state.copyWith(cardGroups: groups);
  }

  void autoSortHand() {
    if (state.isHandLocked) return;
    final allCards = _allCards();
    final sorted = List<Card>.from(allCards)
      ..sort((a, b) {
        if (a.isPrintedJoker) return 1;
        if (b.isPrintedJoker) return -1;
        int suitComp = (a.suit?.index ?? 0).compareTo(b.suit?.index ?? 0);
        if (suitComp != 0) return suitComp;
        return SequenceValidator.rankToLowValue(a.rank!).compareTo(SequenceValidator.rankToLowValue(b.rank!));
      });

    final newGroups = [
      CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: CardGroupType.deadwood,
        cards: sorted,
        isValid: false,
      ),
    ];

    _revalidateGroups(newGroups, _effectiveWildJoker);
    final score = _recalculateScore(newGroups, _effectiveWildJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, newGroups);
    }

    state = state.copyWith(cardGroups: newGroups, currentScore: score);
    _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.sorted);
  }

  void autoGroupHand() {
    if (state.isHandLocked) return;
    final allCards = _allCards();
    if (allCards.isEmpty) return;

    final openJoker = _effectiveWildJoker;
    if (allCards.length >= 14) {
      // 14+ cards: Partition all cards to find melds and best discard card
      final partition14 = HandPartitioner.findBestPartition(allCards, openJoker);
      Card? bestDiscardCard;

      final deadwoodCards = <Card>[];
      for (final grp in partition14.groups) {
        if (!grp.isValid || grp.type == HandGroupType.invalid) {
          deadwoodCards.addAll(grp.cards);
        }
      }

      if (deadwoodCards.isNotEmpty) {
        // Discard highest point non-joker card
        deadwoodCards.sort((a, b) {
          final isAJoker = a.isPrintedJoker || (openJoker != null && a.rank == openJoker.rank);
          final isBJoker = b.isPrintedJoker || (openJoker != null && b.rank == openJoker.rank);
          if (isAJoker && !isBJoker) return 1;
          if (!isAJoker && isBJoker) return -1;
          return Scoring.getCardValue(b, openJoker).compareTo(Scoring.getCardValue(a, openJoker));
        });
        bestDiscardCard = deadwoodCards.first;
      } else {
        // All 14 cards are part of valid groups: pick surplus card from a 4+ card group
        for (final grp in partition14.groups.reversed) {
          if (grp.cards.length >= 4) {
            bestDiscardCard = grp.cards.last;
            break;
          }
        }
        bestDiscardCard ??= allCards.last;
      }

      final remaining13 = List<Card>.from(allCards)..remove(bestDiscardCard);
      final best13Partition = HandPartitioner.findBestPartition(remaining13, openJoker);

      final newGroups = <CardGroup>[];
      for (final grp in best13Partition.groups) {
        if (grp.cards.isEmpty) continue;
        final type = _detectGroupType(grp.cards, openJoker);
        newGroups.add(CardGroup(
          id: 'grp_${_groupIdCounter++}',
          type: type,
          cards: List<Card>.from(grp.cards),
          isValid: type != CardGroupType.deadwood,
        ));
      }

      // Add the 14th card as the discard group
      newGroups.add(CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: CardGroupType.deadwood,
        cards: [bestDiscardCard],
        isValid: false,
        customLabel: 'DISCARD',
      ));

      _revalidateGroups(newGroups, openJoker);
      final score = _recalculateScore(newGroups, openJoker);

      final user = _ref.read(authProvider);
      if (state.gameState != null && user != null) {
        _persistGroups(state.gameState!.gameId, user.uid, newGroups);
      }

      state = state.copyWith(
        cardGroups: newGroups,
        currentScore: score,
        selectedCard: bestDiscardCard,
        selectedCards: {bestDiscardCard},
      );
      _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.grouped);
      return;
    }

    final partition = HandPartitioner.findBestPartition(allCards, openJoker);
    final newGroups = <CardGroup>[];

    for (final grp in partition.groups) {
      if (grp.cards.isEmpty) continue;
      final type = _detectGroupType(grp.cards, openJoker);
      newGroups.add(CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: type,
        cards: List<Card>.from(grp.cards),
        isValid: type != CardGroupType.deadwood,
      ));
    }

    _revalidateGroups(newGroups, openJoker);
    final score = _recalculateScore(newGroups, openJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, newGroups);
    }

    state = state.copyWith(cardGroups: newGroups, currentScore: score);
    _ref.read(gameUIProvider.notifier).triggerAction(GameActionType.grouped);
  }

  bool _isHandlingTimeout = false;

  Future<void> _runTimerAction(Future<void> Function() run) async {
    if (_isHandlingTimeout) return;
    _isHandlingTimeout = true;
    try {
      await run();
    } catch (error) {
      debugPrint('[MultiplayerGameNotifier] Timer action failed: $error');
    } finally {
      _isHandlingTimeout = false;
    }
  }

  Future<void> handleTurnTimeout() async {
    if (_isHandlingTimeout) return;
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null || game.status != 'IN_PROGRESS') return;
    if (game.currentTurnPlayerId != user.uid) return;

    await _runTimerAction(() => _service.forceAdvanceTurnOnTimeout(game.gameId,
        expectedRound: game.currentRound, expectedTurnNumber: game.turnNumber));
  }

  bool _isHeartbeatInProgress = false;
  Future<void> recordHeartbeat() async {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null || _isHeartbeatInProgress) return;
    _isHeartbeatInProgress = true;
    try {
      await _service.recordPlayerHeartbeat(gameId: game.gameId, uid: user.uid);
    } catch (error) {
      debugPrint('[MultiplayerGameNotifier] Heartbeat failed: $error');
    } finally {
      _isHeartbeatInProgress = false;
    }
  }

  Future<void> markDisconnected({String? gameId}) async {
    if (!mounted) return;
    final game = state.gameState;
    if (game == null || (gameId != null && game.gameId != gameId)) return;
    final user = _ref.read(authProvider);
    if (user == null || (_watchedUid != null && user.uid != _watchedUid)) return;
    try {
      await _service.markPlayerDisconnected(gameId: game.gameId, uid: user.uid);
    } catch (error) {
      debugPrint('[MultiplayerGameNotifier] Disconnect signal failed: $error');
    }
  }

  bool _isCheckingDisconnections = false;
  Future<void> checkDisconnections() async {
    final game = state.gameState;
    if (game == null || game.isCompleted || _isCheckingDisconnections) return;
    final now = _service.syncedServerNow;
    final hasCandidate = game.players.any((p) {
      final last = _service.isOnline ? p.lastHeartbeat : p.disconnectedAt;
      return p.status == 'ACTIVE' && last != null && (_service.isOnline || !p.connected) &&
          now.difference(last).inSeconds >= 180;
    });
    if (!hasCandidate) return;

    _isCheckingDisconnections = true;
    try {
      await _runTimerAction(() => _service.checkDisconnections(game.gameId));
    } finally {
      _isCheckingDisconnections = false;
    }
  }

  Future<void> forceAdvanceTurnOnTimeout() async {
    final game = state.gameState;
    if (game == null || game.status != 'IN_PROGRESS') return;
    await _runTimerAction(() => _service.forceAdvanceTurnOnTimeout(game.gameId,
        expectedRound: game.currentRound, expectedTurnNumber: game.turnNumber));
  }

  /// Start next round immediately (e.g. host clicks 'Deal Now' during ROUND_OVER)
  Future<void> startNextRound() async {
    final game = state.gameState;
    if (game == null || game.status != 'ROUND_OVER') return;
    await _runTimerAction(() => _service.startNextRound(game.gameId, expectedRound: game.currentRound));
  }

  /// Host table owner action to conclude game at any moment
  Future<void> endGameByHost() async {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null || game.isCompleted) return;

    state = state.copyWith(isSubmitting: true);
    try {
      await _service.endGameByHost(gameId: game.gameId, myUid: user.uid);
      state = state.copyWith(isSubmitting: false);
    } catch (e) {
      state = state.copyWith(isSubmitting: false, statusMessage: e.toString());
      rethrow;
    }
  }

  /// Host table owner action to remove/kick a player during the game
  Future<void> removePlayerByHost(String targetUid) async {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game == null || user == null || game.isCompleted) return;

    state = state.copyWith(isSubmitting: true);
    try {
      await _service.removePlayerByHost(
        gameId: game.gameId,
        hostUid: user.uid,
        targetUid: targetUid,
      );
      state = state.copyWith(isSubmitting: false);
    } catch (e) {
      state = state.copyWith(isSubmitting: false, statusMessage: e.toString());
      rethrow;
    }
  }

  /// Player confirmed leaving the table mid-match. During their own turn before
  /// drawing this performs a real drop (penalty); then it tells the server the
  /// player is leaving (best effort) and stops watching the game.
  Future<void> leaveGame() async {
    final game = state.gameState;
    final user = _ref.read(authProvider);
    if (game != null && user != null && !game.isCompleted) {
      final me = game.players.where((p) => p.uid == user.uid).firstOrNull;
      final isActive = me != null && me.status == 'ACTIVE';
      // Not before the first move: the server cancels and refunds a coin match left that early,
      // which a drop would turn into a win for the opponent.
      final firstMove = game.currentRound == 1 && game.turnNumber == 0;
      if (isActive && !firstMove && game.status == 'IN_PROGRESS' && game.isMyTurn(user.uid) &&
          game.isDrawPhase && !state.isSubmitting) {
        await dropGame();
      }
      try {
        await _service.leaveGame(gameId: game.gameId, tableId: game.tableId, uid: user.uid);
      } catch (error) {
        debugPrint('[MultiplayerGameNotifier] leaveGame failed: $error');
      }
    }
    stopWatching();
  }

  void groupSelectedCards([List<Card>? cardsToGroup]) {
    final targets = cardsToGroup ??
        (state.selectedCards.isNotEmpty
            ? state.selectedCards.toList()
            : (state.selectedCard != null ? [state.selectedCard!] : <Card>[]));
    if (targets.isEmpty) return;
    final currentCards = _allCards();
    final validCardsToGroup = <Card>[];
    for (final c in targets) {
      if (currentCards.any((card) => card.cardId == c.cardId || card == c)) {
        validCardsToGroup.add(c);
      }
    }
    if (validCardsToGroup.isEmpty) return;

    final updated = List<CardGroup>.from(state.cardGroups);
    for (final c in validCardsToGroup) {
      for (int i = 0; i < updated.length; i++) {
        final cards = List<Card>.from(updated[i].cards);
        final idx = cards.indexWhere((card) => card.cardId == c.cardId || card == c);
        if (idx >= 0) {
          cards.removeAt(idx);
          updated[i] = updated[i].copyWith(cards: cards);
          break; // Stop after removing 1 instance!
        }
      }
    }
    _cleanupEmptyGroups(updated);
    final type = _detectGroupType(validCardsToGroup, _effectiveWildJoker);
    updated.add(CardGroup(
      id: 'grp_${_groupIdCounter++}',
      type: type,
      cards: List<Card>.from(validCardsToGroup),
      isValid: type != CardGroupType.deadwood,
    ));

    _revalidateGroups(updated, _effectiveWildJoker);
    final score = _recalculateScore(updated, _effectiveWildJoker);

    final user = _ref.read(authProvider);
    if (state.gameState != null && user != null) {
      _persistGroups(state.gameState!.gameId, user.uid, updated);
    }

    state = state.copyWith(
      cardGroups: updated,
      currentScore: score,
      clearSelectedCard: true,
      selectedCards: const {},
    );
  }

  @visibleForTesting

  List<CardGroup> syncGroupsWithHandForTesting(List<CardGroup> currentGroups, List<Card> serverHand, Card? openJoker) =>

      _syncGroupsWithHand(currentGroups, serverHand, openJoker);



  List<CardGroup> _syncGroupsWithHand(List<CardGroup> currentGroups, List<Card> serverHand, Card? openJoker) {
    final serverCardsRemaining = List<Card>.from(serverHand);

    // Defense against snapshot race conditions:
    // Filter out stale ghost cards that were discarded by this client during this round
    // but still linger in a stale server snapshot, unless legitimately drawn from open pile.
    final openDrawnInt = state.gameState?.cardDrawnFromOpenThisTurn?.toInt();
    if (!_service.isOnline) {
      serverCardsRemaining.removeWhere((c) =>
          _discardedCardIntsThisRound.contains(c.toInt()) && c.toInt() != openDrawnInt);
    }
    final updatedGroups = <CardGroup>[];

    for (final group in currentGroups) {
      final keptCards = <Card>[];
      for (final card in group.cards) {
        // Step 1: Look for exact card match (including deck index and printed joker)
        int idx = serverCardsRemaining.indexWhere((c) =>
            c.cardId == card.cardId || c.toInt() == card.toInt() || c == card);
        // Step 2: If no exact match (due to deckIndex difference across shoe in Indian Rummy),
        // match by rank + suit + isPrintedJoker so card remains in its exact group!
        if (!_service.isOnline && idx < 0) {
          idx = serverCardsRemaining.indexWhere((c) =>
              c.isPrintedJoker == card.isPrintedJoker &&
              (c.isPrintedJoker || (c.suit == card.suit && c.rank == card.rank)));
        }
        if (idx >= 0) {
          keptCards.add(serverCardsRemaining.removeAt(idx));
        } else if (!_service.isOnline && !_discardedCardIntsThisRound.contains(card.toInt())) {
          // Card was NOT in server snapshot, but was NOT discarded either.
          // It is a valid locally drawn card that must be preserved!
          keptCards.add(card);
        }
      }
      if (keptCards.isNotEmpty) {
        updatedGroups.add(group.copyWith(cards: keptCards));
      }
    }

    int totalKept = updatedGroups.fold<int>(0, (sum, g) => sum + g.cards.length);
    // Strict Invariant: If fewer than 13 cards matched when serverHand has 13+ cards,
    // local groups have lost cards or are stale. Discard stale grouping and partition the entire fresh hand cleanly!
    if (serverHand.length >= 13 && totalKept < 13) {
      final partition = HandPartitioner.findBestPartition(serverHand, openJoker);
      final cleanGroups = <CardGroup>[];
      for (final grp in partition.groups) {
        if (grp.cards.isNotEmpty) {
          final type = _detectGroupType(grp.cards, openJoker);
          cleanGroups.add(CardGroup(
            id: 'grp_${_groupIdCounter++}',
            type: type,
            cards: List<Card>.from(grp.cards),
            isValid: type != CardGroupType.deadwood,
          ));
        }
      }
      return cleanGroups;
    }

    // Newly arrived cards from server:
    if (updatedGroups.isEmpty && serverCardsRemaining.isNotEmpty) {
      // Entire hand arrived clean without matching stale saved groups -> find optimal partition!
      final partition = HandPartitioner.findBestPartition(serverCardsRemaining, openJoker);
      for (final grp in partition.groups) {
        if (grp.cards.isNotEmpty) {
          final type = _detectGroupType(grp.cards, openJoker);
          updatedGroups.add(CardGroup(
            id: 'grp_${_groupIdCounter++}',
            type: type,
            cards: List<Card>.from(grp.cards),
            isValid: type != CardGroupType.deadwood,
          ));
        }
      }
    } else if (serverCardsRemaining.length == 1) {
      // Exactly 1 newly drawn card arrived from server
      updatedGroups.add(CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: CardGroupType.deadwood,
        cards: [serverCardsRemaining.first],
        isValid: false,
        customLabel: 'DRAWN',
      ));
    } else if (serverCardsRemaining.length > 1) {
      // Multiple surplus cards -> bundle together into 1 deadwood group rather than splitting into 1-card groups!
      updatedGroups.add(CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: CardGroupType.deadwood,
        cards: List<Card>.from(serverCardsRemaining),
        isValid: false,
      ));
    }

    _cleanupEmptyGroups(updatedGroups);
    return updatedGroups;
  }

  List<Card> _allCards() {
    return state.cardGroups.expand((g) => g.cards).toList();
  }

  CardGroupType _detectGroupType(List<Card> cards, Card? wildJoker) {
    if (cards.length < 3) return CardGroupType.deadwood;

    final seqRes = SequenceValidator.validate(cards, wildJoker);
    if (seqRes.isValid) {
      return seqRes.type == SequenceType.pure
          ? CardGroupType.pureSequence
          : CardGroupType.impureSequence;
    }

    final setRes = SetValidator.validate(cards, wildJoker);
    if (setRes.isValid) {
      return CardGroupType.set;
    }

    return CardGroupType.deadwood;
  }

  void _revalidateGroups(List<CardGroup> groups, Card? wildJoker) {
    for (var i = 0; i < groups.length; i++) {
      final group = groups[i];
      if (group.cards.length < 3) {
        groups[i] = group.copyWith(
          type: CardGroupType.deadwood,
          isValid: false,
          customLabel: group.customLabel == 'DRAWN' ? 'DRAWN' : (group.customLabel == 'DISCARD' ? 'DISCARD' : null),
          clearCustomLabel: group.customLabel != 'DRAWN' && group.customLabel != 'DISCARD',
        );
        continue;
      }

      final type = _detectGroupType(group.cards, wildJoker);
      final isValid = type != CardGroupType.deadwood;
      groups[i] = group.copyWith(
        type: type,
        isValid: isValid,
        clearCustomLabel: true,
      );
    }
  }

  int _recalculateScore(List<CardGroup> groups, Card? wildJoker) {
    return Scoring.calculateHandDeadwood(
      groups: groups.map((g) => g.cards).toList(),
      wildJoker: wildJoker,
      maxPenalty: 80,
    );
  }

  void _cleanupEmptyGroups(List<CardGroup> groups) {
    groups.removeWhere((g) => g.isEmpty);
    if (groups.isEmpty) {
      groups.add(CardGroup(
        id: 'grp_${_groupIdCounter++}',
        type: CardGroupType.deadwood,
        cards: [],
        isValid: false,
      ));
    }
  }

  void _clearDrawnTags(List<CardGroup> groups) {
    for (var i = 0; i < groups.length; i++) {
      if (groups[i].customLabel == 'DRAWN') {
        groups[i] = groups[i].copyWith(clearCustomLabel: true);
      }
    }
  }

  List<CardGroup> _removeCardFromGroups(List<CardGroup> groups, Card card) {
    final result = <CardGroup>[];
    bool removed = false;
    for (final g in groups) {
      final cards = List<Card>.from(g.cards);
      if (!removed) {
        int idx = cards.indexWhere((c) => c.cardId == card.cardId || c.toInt() == card.toInt() || c == card);
        if (idx < 0) {
          idx = cards.indexWhere((c) =>
              c.isPrintedJoker == card.isPrintedJoker &&
              (c.isPrintedJoker || (c.suit == card.suit && c.rank == card.rank)));
        }
        if (idx >= 0) {
          cards.removeAt(idx);
          removed = true;
        }
      }
      if (cards.isNotEmpty) {
        result.add(g.copyWith(cards: cards));
      }
    }
    return result;
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}

final multiplayerGameProvider = StateNotifierProvider<MultiplayerGameNotifier, MultiplayerGameTableState>((ref) {
  return MultiplayerGameNotifier(ref.watch(multiplayerServiceProvider), ref);
});
