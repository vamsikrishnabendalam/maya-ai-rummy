import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:game_engine/game_engine.dart';
import 'multiplayer_action_queue.dart';
import '../models/table_models.dart';
import '../../auth/models/multiplayer_user.dart';
import '../../../../core/config/firebase_config.dart';

class MultiplayerService {
  static final MultiplayerService _instance = MultiplayerService._internal();
  factory MultiplayerService() => _instance;
  MultiplayerService._internal();


  /// Serialized FIFO action queue for network resilience and deadlock prevention
  final MultiplayerActionQueue actionQueue = MultiplayerActionQueue();

  /// Synced Firestore universal clock offset (ms)
  int _serverClockOffsetMs = 0;
  int get serverClockOffsetMs => _serverClockOffsetMs;
  DateTime get syncedServerNow => DateTime.now().add(Duration(milliseconds: _serverClockOffsetMs));

  /// Realtime connection & latency tracking for network indicator
  int _lastPingMs = 32;
  int get lastPingMs => _lastPingMs;

  bool _isOffline = false;
  bool get isOffline => _isOffline;

  final ValueNotifier<int> pingNotifier = ValueNotifier<int>(32);
  final ValueNotifier<bool> offlineNotifier = ValueNotifier<bool>(false);

  void recordPing(int elapsedMs, {bool? offline}) {
    // print('RECORD PING CALLED: $elapsedMs');
    final clamped = elapsedMs.clamp(12, 9999);
    // Exponential smoothing: 60% existing, 40% new
    _lastPingMs = ((_lastPingMs * 3) + (clamped * 2)) ~/ 5;
    if (offline != null) {
      _isOffline = offline;
    }
    if (pingNotifier.value != _lastPingMs) {
      pingNotifier.value = _lastPingMs;
    }
    if (offline != null && offlineNotifier.value != _isOffline) {
      offlineNotifier.value = _isOffline;
    }
  }

  void setOffline(bool offline) {
    if (_isOffline != offline) {
      _isOffline = offline;
      offlineNotifier.value = offline;
    }
  }

  @visibleForTesting
  void resetPingForTesting() {
    _lastPingMs = 32;
    _isOffline = false;
    pingNotifier.value = 32;
    offlineNotifier.value = false;
  }

  void updateServerClockOffset(DateTime serverTime) {
    final localNowMs = DateTime.now().millisecondsSinceEpoch;
    final diff = serverTime.millisecondsSinceEpoch - localNowMs;
    if (_serverClockOffsetMs == 0) {
      _serverClockOffsetMs = diff;
    } else {
      // Exponential moving average: 80% previous, 20% new
      _serverClockOffsetMs = ((_serverClockOffsetMs * 4) + diff) ~/ 5;
    }
  }

  /// Helper: Generate collision-free, unambiguous alphanumeric room code (omits 0, O, 1, I)
  static String generateRoomCode([int length = 6]) {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rand = math.Random.secure();
    return List.generate(length, (_) => chars[rand.nextInt(chars.length)]).join();
  }

  static DateTime? parseDate(dynamic d) {
    if (d == null) return null;
    if (d is DateTime) return d;
    try {
      if ((d as dynamic).toDate != null) return (d as dynamic).toDate() as DateTime;
    } catch (_) {}
    if (d is String) return DateTime.tryParse(d);
    return null;
  }

  static String resolveNextActiveSeatPlayer(List<TablePlayer> players, String currentUid) {
    final active = players.where((p) => p.status == 'ACTIVE').toList()
      ..sort((a, b) => a.seatIndex.compareTo(b.seatIndex));
    if (active.isEmpty) return currentUid;
    final curIdx = active.indexWhere((p) => p.uid == currentUid);
    if (curIdx < 0) {
      final cur = players.firstWhere((p) => p.uid == currentUid, orElse: () => players.first);
      final nextActive = active.firstWhere((p) => p.seatIndex > cur.seatIndex, orElse: () => active.first);
      return nextActive.uid;
    }
    return active[(curIdx + 1) % active.length].uid;
  }

  static String resolveNextActiveSeatPlayerFromRaw(List<dynamic> rawPlayers, String currentUid) {
    final active = rawPlayers
        .map((p) => Map<String, dynamic>.from(p as Map))
        .where((p) => p['status'] == 'ACTIVE')
        .toList()
      ..sort((a, b) => ((a['seatIndex'] as num?)?.toInt() ?? 0).compareTo((b['seatIndex'] as num?)?.toInt() ?? 0));
    if (active.isEmpty) return currentUid;
    final curIdx = active.indexWhere((p) => p['uid'] == currentUid);
    if (curIdx < 0) {
      final curMap = rawPlayers.firstWhere((p) => (p as Map)['uid'] == currentUid, orElse: () => rawPlayers.first) as Map;
      final currentSeat = (curMap['seatIndex'] as num?)?.toInt() ?? 0;
      final nextActive = active.firstWhere(
        (p) => ((p['seatIndex'] as num?)?.toInt() ?? 0) > currentSeat,
        orElse: () => active.first,
      );
      return nextActive['uid'] as String;
    }
    return active[(curIdx + 1) % active.length]['uid'] as String;
  }

  FirebaseFirestore? get _firestore => FirebaseConfig.isInitialized ? FirebaseFirestore.instance : null;
  FirebaseFunctions? get _functions => FirebaseConfig.isInitialized ? FirebaseFunctions.instance : null;


  bool get isOnline => _functions != null;

  Future<Map<String, dynamic>> _remote(
    String name,
    Map<String, dynamic> data, {
    bool idempotent = false,
  }) async {
    final payload = {
      ...data,
      if (idempotent) 'actionId': '${DateTime.now().microsecondsSinceEpoch}_${generateRoomCode(16)}',
    };
    // A function waking from a cold start can take 7-10 s before it answers;
    // a shorter timeout reports a failure for a call that actually succeeded.
    final callable = _functions!.httpsCallable(
      name, options: HttpsCallableOptions(timeout: const Duration(seconds: 25)),
    );
    for (var attempt = 0; ; attempt++) {
      final stopwatch = Stopwatch()..start();
      try {
        final reply = await callable.call<Map<String, dynamic>>(payload);
        final serverTime = reply.data['serverNow'];
        if (serverTime is int && stopwatch.elapsedMilliseconds < 3000) {
          updateServerClockOffset(DateTime.fromMillisecondsSinceEpoch(
            serverTime + stopwatch.elapsedMilliseconds ~/ 2,
          ));
        }
        recordPing(stopwatch.elapsedMilliseconds, offline: false);
        return reply.data;
      } on FirebaseFunctionsException catch (error) {
        if (!{'unavailable', 'deadline-exceeded'}.contains(error.code)) rethrow;
        setOffline(true);
        if (!idempotent || attempt == 1) rethrow;
      }
    }
  }

  Future<Map<String, dynamic>> _gameAction(
    String gameId,
    String action, {
    int? expectedRound,
    int? expectedTurnNumber,
    Map<String, dynamic> data = const {},
    bool idempotent = true,
  }) {
    return _remote('gameAction', {
      'gameId': gameId,
      'action': action,
      if (expectedRound != null) 'expectedRound': expectedRound,
      if (expectedTurnNumber != null) 'expectedTurnNumber': expectedTurnNumber,
      ...data,
    }, idempotent: idempotent);
  }

  // Local fallback mock state for offline / preview testing
  final Map<String, TableLobby> _mockTables = {};
  final Map<String, String> _mockTablePasswords = {};
  final Map<String, MultiplayerGameState> _mockGames = {};
  final Map<String, List<Card>> _mockPrivateHands = {}; // key: "gameId_uid"
  final Map<String, StreamController<TableLobby>> _tableControllers = {};
  final Map<String, StreamController<MultiplayerGameState>> _gameControllers = {};
  Timer? _roundTransitionTimer;

  // --------------- Table Lobby Management ---------------

  /// Create Table
  Future<Map<String, String>> createTable({
    required MultiplayerUser user,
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
    if (isOnline) {
      final result = await _remote('createTable', {
        'tableName': tableName, 'maxPlayers': maxPlayers, 'password': password,
        'gameMode': gameMode, 'turnTimerSeconds': turnTimerSeconds,
        'firstDropPenalty': firstDropPenalty, 'middleDropPenalty': middleDropPenalty,
        'maxPenalty': maxPenalty, 'entryType': entryType, 'entryCoins': entryCoins,
        'jokerMode': jokerMode, 'displayName': user.displayName, 'photoURL': user.photoURL,
      }, idempotent: true);
      return {'tableId': result['tableId'] as String, 'roomCode': result['roomCode'] as String};
    }

    final isCoin = entryType == 'COIN';
    const creationFee = 50;
    if (isCoin) {
      if (user.isGuest) {
        throw Exception('Guest players cannot create coin tables. Please sign in with Google.');
      }
      if (entryCoins < 100) {
        throw Exception('Minimum entry fee for coin tables is 100 virtual coins.');
      }
      if (user.coins < (entryCoins + creationFee)) {
        throw Exception('Insufficient virtual coins (${user.coins} available, ${entryCoins + creationFee} required for creation and entry).');
      }
    }

    final roomCode = generateRoomCode(6);
    final tableId = 'tbl_${DateTime.now().millisecondsSinceEpoch}_$roomCode';

    final hostPlayer = TablePlayer(
      uid: user.uid,
      displayName: user.displayName,
      photoURL: user.photoURL,
      seatIndex: 0,
      isHost: true,
      connected: true,
    );

    final lobby = TableLobby(
      tableId: tableId,
      roomCode: roomCode,
      tableName: tableName.isEmpty ? "${user.displayName}'s Table" : tableName,
      hostUid: user.uid,
      maxPlayers: maxPlayers,
      playerCount: 1,
      status: 'WAITING',
      hasPassword: password != null && password.isNotEmpty,
      players: [hostPlayer],
      gameMode: gameMode,
      turnTimerSeconds: turnTimerSeconds,
      firstDropPenalty: firstDropPenalty,
      middleDropPenalty: middleDropPenalty,
      maxPenalty: maxPenalty,
      entryType: entryType,
      entryCoins: isCoin ? entryCoins : 0,
      creationFee: isCoin ? creationFee : 0,
      prizePool: isCoin ? entryCoins : 0,
      jokerMode: jokerMode,
    );

    _mockTables[tableId] = lobby;
    if (lobby.hasPassword) _mockTablePasswords[tableId] = password!.trim();
    _getOrCreateTableController(tableId).add(lobby);


    return {'tableId': tableId, 'roomCode': roomCode};
  }

  /// Join Table by Room Code
  Future<Map<String, dynamic>> joinTable({
    required MultiplayerUser user,
    required String roomCode,
    String? password,
  }) async {
    if (isOnline) {
      // Safe to retry: joining a table you already sit at returns your seat.
      return _remote('joinTable', {
        'roomCode': roomCode, 'password': password,
        'displayName': user.displayName, 'photoURL': user.photoURL,
      }, idempotent: true);
    }
    final cleanCode = roomCode.toUpperCase().trim();


    // Local / Offline fallback lookup
    TableLobby? found;
    for (final t in _mockTables.values) {
      if (t.roomCode == cleanCode) {
        found = t;
        break;
      }
    }

    if (found == null) {
      throw Exception('Table $cleanCode not found. Please verify the room code.');
    }

    // If player was previously kicked by host from this table, deny re-entry
    if (found.kickedPlayerUids.contains(user.uid)) {
      throw Exception('You were removed from this table by the host.');
    }

    // Check if player is ALREADY seated in this table
    final existingPlayerIndex = found.players.indexWhere((p) => p.uid == user.uid);
    if (existingPlayerIndex >= 0) {
      return {
        'tableId': found.tableId,
        'roomCode': found.roomCode,
        'seatIndex': found.players[existingPlayerIndex].seatIndex,
        'activeGameId': found.activeGameId,
        'status': found.status,
      };
    }

    if (found.status == 'PLAYING') {
      throw Exception('Game has already started in room $cleanCode. Spectating or joining mid-game is not permitted.');
    }

    if (found.status == 'COMPLETED' || found.status == 'FINISHED' || found.status == 'ABANDONED') {
      throw Exception('Table $cleanCode has concluded or expired.');
    }

    if (found.hasPassword && _mockTablePasswords[found.tableId] != password?.trim()) {
      throw StateError('Incorrect table password.');
    }

    if (found.players.length >= found.maxPlayers) {
      throw Exception('Table $cleanCode is full (${found.players.length}/${found.maxPlayers} players).');
    }

    if (found.isCoinTable) {
      if (user.isGuest) {
        throw Exception('Guest players cannot join coin tables. Please sign in with Google.');
      }
      if (user.coins < found.entryCoins) {
        throw Exception('Insufficient virtual coins (${user.coins} available, ${found.entryCoins} required).');
      }
    }

    final takenSeats = found.players.map((p) => p.seatIndex).toSet();
    int seatIndex = 0;
    while (takenSeats.contains(seatIndex)) {
      seatIndex++;
    }

    final newPlayer = TablePlayer(
      uid: user.uid,
      displayName: user.displayName,
      photoURL: user.photoURL,
      seatIndex: seatIndex,
      isHost: false,
      connected: true,
    );

    final updatedPlayers = [...found.players, newPlayer];
    final updatedLobby = found.copyWith(
      players: updatedPlayers,
      playerCount: updatedPlayers.length,
      prizePool: found.prizePool + (found.isCoinTable ? found.entryCoins : 0),
    );

    _mockTables[found.tableId] = updatedLobby;
    _getOrCreateTableController(found.tableId).add(updatedLobby);

    return {
      'tableId': found.tableId,
      'roomCode': found.roomCode,
      'seatIndex': seatIndex,
      'activeGameId': found.activeGameId,
      'status': found.status,
    };
  }

  /// Leave Table
  Future<void> leaveTable(String tableId, String uid) async {
    if (isOnline) {
      await _remote('leaveTable', {'tableId': tableId});
      return;
    }

    final lobby = _mockTables[tableId];
    if (lobby != null) {
      final rem = lobby.players.where((p) => p.uid != uid).toList();
      TableLobby updated;
      if (rem.isEmpty) {
        updated = lobby.copyWith(status: 'ABANDONED', players: [], prizePool: 0);
      } else {
        if (lobby.hostUid == uid) {
          rem[0] = rem[0].copyWith(isHost: true);
        }
        updated = lobby.copyWith(
          players: rem,
          playerCount: rem.length,
          hostUid: rem[0].uid,
          prizePool: lobby.prizePool - (lobby.isCoinTable ? lobby.entryCoins : 0),
        );
      }
      _mockTables[tableId] = updated;
      _getOrCreateTableController(tableId).add(updated);

    }
  }

  /// Player leaves a game that is already running (after confirming the exit dialog).
  ///
  /// The server's `leaveTable` turns this into a `leaveGame` forfeit while the table is
  /// PLAYING: the extra card is returned, the turn moves on and the player is not dealt
  /// into later rounds. Before the first move of a coin match that would leave one
  /// player, the match is cancelled and every entry fee refunded instead.
  Future<void> leaveGame({required String gameId, required String tableId, required String uid}) async {
    if (tableId.isNotEmpty) {
      await leaveTable(tableId, uid);
    } else if (gameId.isNotEmpty && isOnline) {
      await _gameAction(gameId, 'leaveGame');
    }
  }

  /// Tells the server this seated lobby player is still here. Seats not seen for
  /// 5 minutes are released (and refunded) by the scheduled sweep.
  Future<void> pingLobbyPresence(String tableId) async {
    if (!isOnline || tableId.isEmpty) return;
    try {
      await _remote('updatePresence', {'tableId': tableId});
    } catch (e) {
      debugPrint('[MultiplayerService] lobby presence ping failed: $e');
    }
  }

  /// Host Remove / Kick Player from Lobby (Before Game Starts)
  Future<void> kickPlayerFromTable({
    required String tableId,
    required String hostUid,
    required String targetUid,
  }) async {
    if (isOnline) {
      await _remote('kickPlayerFromTable', {'tableId': tableId, 'targetUid': targetUid});
      return;
    }

    // Local / Offline Simulation
    final lobby = _mockTables[tableId];
    if (lobby != null && lobby.hostUid == hostUid && lobby.status == 'WAITING') {
      final rem = lobby.players.where((p) => p.uid != targetUid).toList();
      final updatedKicked = {...lobby.kickedPlayerUids, targetUid}.toList();
      final updated = lobby.copyWith(
        players: rem,
        playerCount: rem.length,
        prizePool: lobby.prizePool - (lobby.isCoinTable ? lobby.entryCoins : 0),
        kickedPlayerUids: updatedKicked,
      );
      _mockTables[tableId] = updated;
      _getOrCreateTableController(tableId).add(updated);
    }
  }

  /// Start Game (Host only) - Authoritative deal of 13 cards per player with full invariants
  Future<String> startGame(String tableId) async {
    if (isOnline) {
      final result = await _remote('startGame', {'tableId': tableId});
      return result['gameId'] as String;
    }

    var lobby = _mockTables[tableId];

    if (lobby == null) {
      throw Exception('Table $tableId not found.');
    }

    // Section 6: Deal Idempotency Check
    if (lobby.status == 'PLAYING' && lobby.activeGameId != null) {
      debugPrint('[MultiplayerService] startGame idempotent recall: already PLAYING, returning activeGameId=${lobby.activeGameId}');
      return lobby.activeGameId!;
    }

    if (lobby.players.length < 2) {
      throw Exception('At least 2 players required to start a game.');
    }

    // Deduplicate players if any duplicate joins slipped through
    final dedupedPlayers = <TablePlayer>[];
    final seenUids = <String>{};
    for (final p in lobby.players) {
      if (!seenUids.contains(p.uid)) {
        seenUids.add(p.uid);
        dedupedPlayers.add(p);
      }
    }
    if (dedupedPlayers.length != lobby.players.length) {
      lobby = lobby.copyWith(players: dedupedPlayers, playerCount: dedupedPlayers.length);
    }

    final gameId = 'game_${DateTime.now().millisecondsSinceEpoch}_${generateRoomCode(6)}';

    // Deck & Cards: 2 players = 1 deck (54 cards), 3+ players = 2 decks (108 cards)
    final numDecks = lobby.players.length <= 2 ? 1 : 2;
    final expectedTotalCards = numDecks * 54;
    final deck = Deck.initialize(numDecks);
    final allCards = List<Card>.from(deck.cards);

    // 1. Cut Open Wild Joker
    final openJoker = allCards.removeLast();
    final effectiveWildRank = JokerUtils.getEffectiveWildRank(openJoker)?.name ?? 'ace';

    // 2. Deal EXACTLY 13 cards to each player (2 to 6 players)
    final playerHands = <String, List<Card>>{};
    for (final p in lobby.players) {
      final hand = <Card>[];
      for (int i = 0; i < 13; i++) {
        hand.add(allCards.removeLast());
      }
      playerHands[p.uid] = hand;
      _mockPrivateHands['${gameId}_${p.uid}'] = hand;
    }

    // 3. Flip first card for Open Discard Pile
    final firstOpenCard = allCards.removeLast();

    // 4. Remaining cards form Authoritative Closed Deck
    final closedDeckInts = allCards.map((c) => c.toInt()).toList();

    final now = DateTime.now();

    // Section 8: Strict Post-Deal Assertion (Every player must have EXACTLY 13 cards)
    for (final p in lobby.players) {
      final pHand = playerHands[p.uid];
      if (pHand == null || pHand.length != 13) {
        final actual = pHand?.length ?? 0;
        debugPrint('[MultiplayerService] DEAL_VALIDATION_FAILED: gameId=$gameId, playerId=${p.uid}, expectedCardCount=13, actualCardCount=$actual, timestamp=${now.toIso8601String()}');
        throw Exception('DEAL_VALIDATION_FAILED: Player ${p.displayName} (${p.uid}) received $actual cards instead of 13.');
      }
    }

    // Section 9: First-Round Physical Invariant & Uniqueness Validation
    final allPhysicalCardsAccounted = <int>[
      openJoker.toInt(),
      firstOpenCard.toInt(),
      ...closedDeckInts,
    ];
    for (final p in lobby.players) {
      allPhysicalCardsAccounted.addAll(playerHands[p.uid]!.map((c) => c.toInt()));
    }

    if (allPhysicalCardsAccounted.length != expectedTotalCards) {
      debugPrint('[MultiplayerService] DEAL_VALIDATION_FAILED: Total cards accounted ${allPhysicalCardsAccounted.length} != $expectedTotalCards');
      throw Exception('DEAL_VALIDATION_FAILED: Total accounted cards ${allPhysicalCardsAccounted.length} != $expectedTotalCards.');
    }

    final distinctAccounted = allPhysicalCardsAccounted.toSet();
    if (distinctAccounted.length != expectedTotalCards) {
      debugPrint('[MultiplayerService] DEAL_VALIDATION_FAILED: Duplicate card detected across table: distinct=${distinctAccounted.length}');
      throw Exception('DEAL_VALIDATION_FAILED: Duplicate physical card ownership detected across table.');
    }

    final isClosedJoker = lobby.jokerMode == 'CLOSED';
    final initialActionLog = [
      {
        'seq': 1,
        'timestamp': now.toIso8601String(),
        'type': 'GAME_STARTED',
        'playerId': lobby.hostUid,
        'description': 'Game started with ${lobby.players.length} players. Room: ${lobby.roomCode}',
      },
      if (isClosedJoker)
        {
          'seq': 2,
          'timestamp': now.toIso8601String(),
          'type': 'CLOSED_JOKER_DRAWN',
          'playerId': lobby.hostUid,
          'description': 'Closed Joker placed face-down. Pure Sequence (Life) required to view.',
        }
      else
        {
          'seq': 2,
          'timestamp': now.toIso8601String(),
          'type': 'OPEN_JOKER_REVEALED',
          'playerId': lobby.hostUid,
          'card': openJoker.toInt(),
          'description': 'Open Joker cut: ${openJoker.label} (${effectiveWildRank.toUpperCase()} is Wild)',
        },
      {
        'seq': 3,
        'timestamp': now.toIso8601String(),
        'type': 'CARDS_DEALT',
        'playerId': lobby.hostUid,
        'card': firstOpenCard.toInt(),
        'description': '13 cards dealt to each player. First discard flipped: ${firstOpenCard.label}',
      },
    ];

    final updatedPlayers = lobby.players.map((p) => p.copyWith(cardCount: 13, status: 'ACTIVE')).toList();

    final mGameState = MultiplayerGameState(
      gameId: gameId,
      tableId: tableId,
      roomCode: lobby.roomCode,
      tableName: lobby.tableName,
      gameMode: lobby.gameMode,
      status: 'IN_PROGRESS',
      playerCount: lobby.players.length,
      currentTurnPlayerId: lobby.players[0].uid,
      turnNumber: 0,
      phase: 'DRAW_PHASE',
      turnTimerSeconds: lobby.turnTimerSeconds,
      firstDropPenalty: lobby.firstDropPenalty,
      middleDropPenalty: lobby.middleDropPenalty,
      maxPenalty: lobby.maxPenalty,
      entryType: lobby.entryType,
      entryCoins: lobby.entryCoins,
      creationFee: lobby.creationFee,
      prizePool: lobby.prizePool > 0 ? lobby.prizePool : (lobby.isCoinTable ? lobby.players.length * lobby.entryCoins : 0),
      turnDeadline: lobby.turnTimerSeconds <= 0 ? null : now.add(Duration(seconds: lobby.turnTimerSeconds + 5)),
      jokerMode: lobby.jokerMode,
      openedJokerPlayerUids: const [],
      openJoker: openJoker,
      effectiveWildRank: effectiveWildRank,
      openPile: [firstOpenCard],
      closedDeck: closedDeckInts,
      closedDeckRemaining: closedDeckInts.length,
      dealerPlayerId: lobby.players.last.uid,
      players: updatedPlayers,
      actionLog: initialActionLog,
      startedAt: now,
    );

    _mockGames[gameId] = mGameState;
    final updatedLobby = lobby.copyWith(status: 'PLAYING', activeGameId: gameId);
    _mockTables[tableId] = updatedLobby;

    _getOrCreateTableController(tableId).add(updatedLobby);
    _getOrCreateGameController(gameId).add(mGameState);


    return gameId;
  }

  // --------------- In-Game Server Actions ---------------

  /// Draw from closed deck (Popped from authoritative remaining closed deck)
  Future<Card> drawFromClosed({
    required String gameId,
    required String myUid,
    int? expectedRound,
    int? expectedTurnNumber,
  }) {
    return actionQueue.enqueue<Card>(
      actionType: 'DRAW_CLOSED',
      expectedTurnNumber: expectedTurnNumber,
      currentTurnNumberGetter: () => _mockGames[gameId]?.turnNumber ?? (expectedTurnNumber ?? 0),
      task: () async {
      if (isOnline) {
        final result = await _gameAction(gameId, 'drawFromClosed', expectedRound: expectedRound,
          expectedTurnNumber: expectedTurnNumber);
        return Card.fromInt(result['drawnCard'] as int);
      }
    // 2. Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null) throw Exception('Game not found');
    if (game.status == 'COMPLETED' || game.status == 'ROUND_OVER' || game.status == 'DECLARING') {
      throw Exception('Game or round is not active.');
    }
    if (game.currentTurnPlayerId != myUid) throw Exception('Not your turn to draw');
    if (!game.isDrawPhase) throw Exception('Not in draw phase');

    List<int> closedDeck = List<int>.from(game.closedDeck);
    List<Card> openPile = List<Card>.from(game.openPile);

    final hand = _mockPrivateHands['${gameId}_$myUid'] ?? [];
    if (hand.length >= 14) {
      throw Exception('Cannot draw: hand already contains 14 cards.');
    }

    if (closedDeck.isEmpty) {
      if (openPile.length <= 1) {
        throw Exception('No cards remaining to draw.');
      }
      final top = openPile.removeLast();
      final myHandInts = hand.map((c) => c.toInt()).toSet();
      final candidateDeck = openPile.map((c) => c.toInt()).toSet().toList();
      candidateDeck.remove(top.toInt());
      candidateDeck.removeWhere((c) => myHandInts.contains(c));
      candidateDeck.shuffle();
      if (candidateDeck.isEmpty) {
        throw Exception('No cards remaining to draw.');
      }
      closedDeck = candidateDeck;
      openPile = [top];
    }

    final drawnCardInt = closedDeck.removeLast();
    final drawnCard = Card.fromInt(drawnCardInt);
    hand.add(drawnCard);

    final updatedPlayers = game.players.map((p) {
      if (p.uid == myUid) return p.copyWith(cardCount: hand.length);
      return p;
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    final pName = updatedPlayers.firstWhere((p) => p.uid == myUid, orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0)).displayName;
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': DateTime.now().toIso8601String(),
      'type': 'DRAW_CLOSED',
      'playerId': myUid,
      'description': '$pName drew a card from Closed Deck',
    });

    final updatedGame = game.copyWith(
      phase: 'DISCARD_PHASE',
      closedDeck: closedDeck,
      closedDeckRemaining: closedDeck.length,
      openPile: openPile,
      clearCardDrawnFromOpen: true,
      players: updatedPlayers,
      myHand: hand,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);

    return drawnCard;
      },
    );
  }

  /// Draw from open pile
  Future<Card> drawFromOpen({
    required String gameId,
    required String myUid,
    int? expectedRound,
    int? expectedTurnNumber,
  }) {
    return actionQueue.enqueue<Card>(
      actionType: 'DRAW_OPEN',
      expectedTurnNumber: expectedTurnNumber,
      currentTurnNumberGetter: () => _mockGames[gameId]?.turnNumber ?? (expectedTurnNumber ?? 0),
      task: () async {
      if (isOnline) {
        final result = await _gameAction(gameId, 'drawFromOpen', expectedRound: expectedRound,
          expectedTurnNumber: expectedTurnNumber);
        return Card.fromInt(result['drawnCard'] as int);
      }
    // 2. Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null || game.openPile.isEmpty) throw Exception('Open pile is empty');
    if (game.currentTurnPlayerId != myUid) throw Exception('Not your turn');
    if (game.status != 'IN_PROGRESS' || !game.isDrawPhase) {
      throw Exception('The game must be in an active draw phase.');
    }

    final hand = _mockPrivateHands['${gameId}_$myUid'] ?? [];
    if (hand.length >= 14) {
      throw Exception('Cannot draw: hand already contains 14 cards.');
    }
    final openPile = List<Card>.from(game.openPile);
    final drawnCard = openPile.removeLast();
    hand.add(drawnCard);

    final updatedPlayers = game.players.map((p) {
      if (p.uid == myUid) return p.copyWith(cardCount: hand.length);
      return p;
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    final pName = updatedPlayers.firstWhere((p) => p.uid == myUid, orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0)).displayName;
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': DateTime.now().toIso8601String(),
      'type': 'DRAW_OPEN',
      'playerId': myUid,
      'card': drawnCard.toInt(),
      'description': '$pName drew ${drawnCard.label} from Open Pile',
    });

    final updatedGame = game.copyWith(
      openPile: openPile,
      phase: 'DISCARD_PHASE',
      cardDrawnFromOpenThisTurn: drawnCard,
      players: updatedPlayers,
      myHand: hand,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);

    return drawnCard;
      },
    );
  }

  /// Discard card with atomic turn rotation and Indian Rummy rules
  Future<void> discardCard({
    required String gameId,
    required String myUid,
    required Card card,
    int? expectedRound,
    int? expectedTurnNumber,
  }) {
    return actionQueue.enqueue<void>(
      actionType: 'DISCARD',
      expectedTurnNumber: expectedTurnNumber,
      currentTurnNumberGetter: () => _mockGames[gameId]?.turnNumber ?? (expectedTurnNumber ?? 0),
      task: () async {
      if (isOnline) {
        await _gameAction(gameId, 'discardCard', expectedRound: expectedRound,
          expectedTurnNumber: expectedTurnNumber, data: {'card': card.toInt()});
        return;
      }
    final game = _mockGames[gameId];
    if (game == null) throw Exception('Game not found');
    if (game.status == 'COMPLETED' || game.status == 'ROUND_OVER' || game.status == 'DECLARING') {
      throw Exception('Game or round is not active.');
    }
    if (game.currentTurnPlayerId != myUid || !game.isDiscardPhase) {
      throw Exception('You can only discard on your own discard turn.');
    }

    if (game.cardDrawnFromOpenThisTurn != null && game.cardDrawnFromOpenThisTurn == card) {
      throw Exception('Cannot discard the card drawn from the open pile in the same turn');
    }

    final hand = _mockPrivateHands['${gameId}_$myUid'] ?? [];
    if (hand.length != 14 || !hand.remove(card)) {
      throw Exception('Discard requires a card from your current 14-card hand.');
    }

    final openPile = List<Card>.from(game.openPile)..add(card);

    // Advance turn to next active player in clockwise circular seat order
    final nextPlayerId = resolveNextActiveSeatPlayer(game.players, myUid);

    final updatedPlayers = game.players.map((p) {
      if (p.uid == myUid) return p.copyWith(cardCount: hand.length, turnsPlayed: p.turnsPlayed + 1);
      return p;
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    final pName = updatedPlayers.firstWhere((p) => p.uid == myUid, orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0)).displayName;
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': DateTime.now().toIso8601String(),
      'type': 'DISCARD',
      'playerId': myUid,
      'card': card.toInt(),
      'description': '$pName discarded ${card.label}',
    });

    final turnTimerSec = game.turnTimerSeconds;
    final nextDeadline = turnTimerSec > 0 ? DateTime.now().add(Duration(seconds: turnTimerSec + 5)) : null;
    final updatedGame = game.copyWith(
      openPile: openPile,
      currentTurnPlayerId: nextPlayerId,
      turnNumber: game.turnNumber + 1,
      phase: 'DRAW_PHASE',
      turnDeadline: nextDeadline,
      clearCardDrawnFromOpen: true,
      players: updatedPlayers,
      myHand: hand,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);
      },
    );
  }

  /// Drop Game during DRAW_PHASE (First Drop or Middle Drop)
  Future<void> dropGame({
    required String gameId,
    required String myUid,
    int? expectedRound,
    int? expectedTurnNumber,
  }) async {
    if (isOnline) {
      await _gameAction(gameId, 'dropGame', expectedRound: expectedRound, expectedTurnNumber: expectedTurnNumber);
      return;
    }
    // 2. Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null) throw Exception('Game not found');
    if (game.currentTurnPlayerId != myUid) throw Exception('Not your turn to drop');
    if (game.phase != 'DRAW_PHASE') throw Exception('Cannot drop after drawing a card. You must discard.');

    final players = List<TablePlayer>.from(game.players);
    final pIdx = players.indexWhere((p) => p.uid == myUid);
    if (pIdx < 0) throw Exception('Player not found in game');

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    final isFirstDrop = game.isPlayerFirstDrop(myUid);
    final penalty = isFirstDrop ? game.firstDropPenalty : game.middleDropPenalty;

    final droppedPlayer = players[pIdx].copyWith(status: 'DROPPED', score: penalty);
    players[pIdx] = droppedPlayer;

    final remainingActive = players.where((p) => p.status == 'ACTIVE').toList();
    final now = DateTime.now();

    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'DROP',
      'playerId': myUid,
      'description': '${droppedPlayer.displayName} dropped from the round ($penalty pts, ${isFirstDrop ? "First Drop" : "Middle Drop"}).',
    });

    if (remainingActive.length <= 1) {
      final winner = remainingActive.isNotEmpty ? remainingActive.first : players.first;
      final mode = game.gameMode;
      final isPoolGame = mode.contains('Pool') || mode.contains('101') || mode.contains('201') || mode.contains('301');
      final isDealsGame = mode.contains('Deals');
      int elimLimit = 201;
      if (mode.contains('101')) elimLimit = 101;
      if (mode.contains('201')) elimLimit = 201;
      if (mode.contains('301')) elimLimit = 301;

      final roundHistory = List<Map<String, dynamic>>.from(game.roundHistory);

      // Compute cumulative scores
      final cumulativeScoresMap = <String, int>{};
      for (final p in players) {
        int prevCum = 0;
        for (int rIdx = roundHistory.length - 1; rIdx >= 0; rIdx--) {
          final rData = roundHistory[rIdx];
          final rResults = (rData['results'] as List<dynamic>?) ?? [];
          final match = rResults.whereType<Map>().where((res) => res['uid'] == p.uid).firstOrNull;
          if (match != null) {
            prevCum = (match['cumulativeScore'] as int?) ?? 0;
            break;
          }
        }
        final roundScore = p.uid == winner.uid ? 0 : p.score;
        cumulativeScoresMap[p.uid] = prevCum + roundScore;
      }

      bool isMatchComplete = false;
      String? tournamentWinnerId;

      if (!isPoolGame && !isDealsGame) {
        isMatchComplete = true;
        tournamentWinnerId = winner.uid;
      } else if (isDealsGame) {
        if (game.currentRound >= 2) {
          isMatchComplete = true;
          TablePlayer? bestPlayer;
          int lowest = 999999;
          for (final p in players) {
            final c = cumulativeScoresMap[p.uid] ?? 999999;
            if (c < lowest) {
              lowest = c;
              bestPlayer = p;
            }
          }
          tournamentWinnerId = bestPlayer?.uid ?? winner.uid;
        }
      } else if (isPoolGame) {
        final nonEliminated = players.where((p) => (cumulativeScoresMap[p.uid] ?? 0) < elimLimit).toList();
        if (nonEliminated.length <= 1) {
          isMatchComplete = true;
          tournamentWinnerId = nonEliminated.isNotEmpty ? nonEliminated.first.uid : winner.uid;
        }
      }

      final thisRoundSummary = {
        'round': game.currentRound,
        'winnerUid': winner.uid,
        'winnerName': winner.displayName,
        'results': players.map((p) {
          final rScore = p.uid == winner.uid ? 0 : p.score;
          final cScore = cumulativeScoresMap[p.uid] ?? rScore;
          final isElim = isPoolGame && cScore >= elimLimit;
          return {
            'uid': p.uid,
            'displayName': p.displayName,
            'roundScore': rScore,
            'cumulativeScore': cScore,
            'isEliminated': isElim,
          };
        }).toList(),
      };
      roundHistory.add(thisRoundSummary);

      if (!isMatchComplete) {
        actionLog.add({
          'seq': actionLog.length + 1,
          'timestamp': now.toIso8601String(),
          'type': 'ROUND_CONCLUDED',
          'description': 'Round ${game.currentRound} finished (Opponent Dropped). Cumulative scores updated. Next round dealing automatically in 6s.',
        });

        final nextRoundStart = now.add(const Duration(seconds: 6));
        final updatedPlayers = players.map((p) {
          final cScore = cumulativeScoresMap[p.uid] ?? p.score;
          final isElim = isPoolGame && cScore >= elimLimit;
          return p.copyWith(
            score: isPoolGame || isDealsGame ? cScore : (p.uid == winner.uid ? 0 : p.score),
            status: isElim ? 'ELIMINATED' : 'ACTIVE',
          );
        }).toList();

        final updatedGame = game.copyWith(
          status: 'ROUND_OVER',
          players: updatedPlayers,
          roundHistory: roundHistory,
          actionLog: actionLog,
          nextRoundStartTime: nextRoundStart,
        );

        _mockGames[gameId] = updatedGame;
        _getOrCreateGameController(gameId).add(updatedGame);

        final isHost = game.players.any((p) => p.uid == myUid && p.isHost);
        if (isHost) {
          _roundTransitionTimer?.cancel();
          _roundTransitionTimer = Timer(const Duration(seconds: 6), () {
            startNextRound(gameId);
          });
        }
      } else {
        final finalResults = players.map((p) {
          final isWin = p.uid == (tournamentWinnerId ?? winner.uid);
          final cScore = cumulativeScoresMap[p.uid] ?? p.score;
          return MultiplayerFinalResult(
            uid: p.uid,
            displayName: p.displayName,
            photoURL: p.photoURL,
            seatIndex: p.seatIndex,
            score: isPoolGame || isDealsGame ? cScore : (isWin ? 0 : p.score),
            isWinner: isWin,
          );
        }).toList();

        final updatedGame = game.copyWith(
          status: 'COMPLETED',
          winnerPlayerId: tournamentWinnerId ?? winner.uid,
          finalResults: finalResults,
          players: players,
          roundHistory: roundHistory,
          actionLog: actionLog,
          endedAt: now,
        );

        _mockGames[gameId] = updatedGame;
        _getOrCreateGameController(gameId).add(updatedGame);
      }
    } else {
      // Advance turn to next active player in clockwise circular seat order
      final nextPlayerId = resolveNextActiveSeatPlayer(players, myUid);
      final nextPlayer = players.firstWhere((p) => p.uid == nextPlayerId, orElse: () => players.first);

      final turnTimerSec = game.turnTimerSeconds;
      final nextDeadline = turnTimerSec > 0 ? now.add(Duration(seconds: turnTimerSec + 5)) : null;

      final updatedGame = game.copyWith(
        players: players,
        currentTurnPlayerId: nextPlayer.uid,
        turnNumber: game.turnNumber + 1,
        phase: 'DRAW_PHASE',
        turnDeadline: nextDeadline,
        clearCardDrawnFromOpen: true,
        actionLog: actionLog,
      );

      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
    }
  }

  /// Reveals the closed joker to a player who has formed Life (Pure Sequence)
  Future<void> openClosedJoker({
    required String gameId,
    required String myUid,
    int? expectedRound,
  }) async {
    if (isOnline) {
      await _gameAction(gameId, 'openClosedJoker', expectedRound: expectedRound);
      return;
    }
    final game = _mockGames[gameId];
    if (game == null) return;
    if (game.status != 'IN_PROGRESS') return;
    if (game.jokerMode != 'CLOSED') return;
    if (game.openedJokerPlayerUids.contains(myUid)) return;

    final player = game.players.firstWhere(
      (p) => p.uid == myUid,
      orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0),
    );
    final now = DateTime.now();
    final updatedOpened = [...game.openedJokerPlayerUids, myUid];
    final jokerLabel = game.openJoker?.label ?? 'Wild Joker';

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'CLOSED_JOKER_OPENED',
      'playerId': myUid,
      'description': '${player.displayName} unlocked and revealed the Closed Joker ($jokerLabel) with Life! 🃏',
    });

    final updatedGame = game.copyWith(
      openedJokerPlayerUids: updatedOpened,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);

  }

  /// Declare Game with pure GameEngine meld verification & point calculation
  Future<Map<String, dynamic>> declareGame({
    required String gameId,
    required String myUid,
    required Card discardCard,
    required List<List<Card>> groups,
    int? expectedRound,
    int? expectedTurnNumber,
  }) {
    return actionQueue.enqueue<Map<String, dynamic>>(
      actionType: 'DECLARE',
      expectedTurnNumber: expectedTurnNumber,
      currentTurnNumberGetter: () => _mockGames[gameId]?.turnNumber ?? (expectedTurnNumber ?? 0),
      task: () async {
      if (isOnline) {
        return _gameAction(gameId, 'declareGame', expectedRound: expectedRound,
          expectedTurnNumber: expectedTurnNumber, data: {'card': discardCard.toInt(), 'groups': groups.map((group) => group.map((card) => card.toInt()).toList()).toList()});
      }
    MultiplayerGameState? game = _mockGames[gameId];
    if (game == null) throw Exception('Game not found');
    if (game.status == 'DECLARING' || game.status == 'COMPLETED') {
      return {'isValid': true, 'message': 'Declaration already processed'};
    }

    if (game.currentTurnPlayerId != myUid) {
      throw Exception('Not your turn to declare.');
    }
    if (game.phase != 'DISCARD_PHASE') {
      throw Exception('Must draw before declaring.');
    }

    final hasSeenJoker = game.hasPlayerOpenedJoker(myUid);
    Card? effectiveJoker = hasSeenJoker ? game.openJoker : null;
    var valRes = DeclarationValidator().validate(groups, effectiveJoker);

    // Closed Joker Declaration Fallback: If show was rejected because the player hadn't manually
    // tapped to reveal the closed joker, but the declared hand possesses a valid Pure Sequence (Life),
    // re-validate using the game's actual joker card. A valid declaration inherently unlocks Life!
    if (!valRes.isValid && game.isClosedJoker && !hasSeenJoker && game.openJoker != null) {
      final allCards = groups.expand((g) => g).toList();
      if (SequenceValidator.hasPureSequenceInHand(allCards)) {
        valRes = DeclarationValidator().validate(groups, game.openJoker);
      }
    }
    final now = syncedServerNow;

    if (valRes.isValid) {
      final winner = game.players.firstWhere((p) => p.uid == myUid,
          orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0));
      final winnerResult = MultiplayerFinalResult(
        uid: myUid,
        displayName: winner.displayName,
        photoURL: winner.photoURL,
        seatIndex: winner.seatIndex,
        score: 0,
        isWinner: true,
      );

      final updatedOpened = (!game.openedJokerPlayerUids.contains(myUid))
          ? [...game.openedJokerPlayerUids, myUid]
          : game.openedJokerPlayerUids;

      final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'DECLARE_VALID',
        'playerId': myUid,
        'card': discardCard.toInt(),
        'description': '${winner.displayName} declared a valid show with 0 points! 👑 Opponents have 30s to arrange their cards and submit final hand.',
      });

      // Authoritative 30s server deadline for active players to submit their hands
      final deadline = now.add(const Duration(seconds: 30));

      final initialResults = <MultiplayerFinalResult>[winnerResult];
      final initialSubmittedUids = <String>[myUid];

      // Auto-resolve any players who have already DROPPED or been ELIMINATED!
      // They do NOT get 30s to sort cards; their dropped/elimination score is fixed!
      for (final p in game.players) {
        if (p.uid == myUid) continue;
        if (p.status == 'DROPPED') {
          initialResults.add(MultiplayerFinalResult(
            uid: p.uid,
            displayName: p.displayName,
            photoURL: p.photoURL,
            seatIndex: p.seatIndex,
            score: p.score, // Keeps the exact drop penalty (e.g. 20 or 40)
            isWinner: false,
          ));
          initialSubmittedUids.add(p.uid);
        } else if (p.status == 'ELIMINATED') {
          initialResults.add(MultiplayerFinalResult(
            uid: p.uid,
            displayName: p.displayName,
            photoURL: p.photoURL,
            seatIndex: p.seatIndex,
            score: p.score > 0 ? p.score : 80,
            isWinner: false,
          ));
          initialSubmittedUids.add(p.uid);
        }
      }

      MultiplayerGameState updatedGame = game.copyWith(
        status: 'DECLARING',
        declaringPlayerId: myUid,
        declaringPlayerName: winner.displayName,
        declarationDeadline: deadline,
        submittedPlayerUids: initialSubmittedUids,
        finishCard: discardCard,
        finalResults: initialResults,
        openedJokerPlayerUids: updatedOpened,
        actionLog: actionLog,
      );

      // If all opponents were already dropped/eliminated or submitted, finalize immediately!
      if (initialSubmittedUids.length >= game.players.length) {
        updatedGame = _finalizeGameResults(updatedGame);
      }

      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);


      return {
        'isValid': true,
        'status': updatedGame.status,
        'message': 'Valid Declaration! You won the game with 0 points!',
      };
    } else {
      // Wrong show: Strict 80 points penalty (or maxPenalty) and eliminate the declaring player from active play
      final pIdx = game.players.indexWhere((p) => p.uid == myUid);
      final declaringPlayer = pIdx >= 0
          ? game.players[pIdx]
          : TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0);

      final players = List<TablePlayer>.from(game.players);
      final wrongShowPenalty = game.maxPenalty > 0 ? game.maxPenalty : 80;
      if (pIdx >= 0) {
        players[pIdx] = declaringPlayer.copyWith(
          status: 'ELIMINATED',
          score: wrongShowPenalty,
          cardCount: 13,
        );
      }

      // Discard card is placed on open pile
      final openPile = List<Card>.from(game.openPile);
      openPile.add(discardCard);

      // Remove discardCard from player's hand in memory
      final mockHand = _mockPrivateHands['${gameId}_$myUid'];
      if (mockHand != null) {
        mockHand.removeWhere((c) => c.toInt() == discardCard.toInt());
      }

      final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'DECLARE_INVALID',
        'playerId': myUid,
        'card': discardCard.toInt(),
        'description': '${declaringPlayer.displayName} submitted an invalid declaration (${valRes.errorMessage}). Penalized $wrongShowPenalty points and eliminated from this deal.',
      });

      final remainingActive = players.where((p) => p.status == 'ACTIVE').toList();

      if (remainingActive.length <= 1) {
        // Lone remaining active player wins the round with 0 points!
        final winner = remainingActive.isNotEmpty ? remainingActive.first : players.first;
        actionLog.add({
          'seq': actionLog.length + 1,
          'timestamp': now.toIso8601String(),
          'type': 'ROUND_WON_BY_DEFAULT',
          'playerId': winner.uid,
          'description': '${winner.displayName} wins Round ${game.currentRound} with 0 points due to invalid declaration by ${declaringPlayer.displayName}! 👑',
        });

        // Set round results: winner gets 0, wrong shower gets 80, others keep their respective round scores
        final roundResults = <MultiplayerFinalResult>[
          MultiplayerFinalResult(
            uid: winner.uid,
            displayName: winner.displayName,
            photoURL: winner.photoURL,
            seatIndex: winner.seatIndex,
            score: 0,
            isWinner: true,
          ),
          MultiplayerFinalResult(
            uid: myUid,
            displayName: declaringPlayer.displayName,
            photoURL: declaringPlayer.photoURL,
            seatIndex: declaringPlayer.seatIndex,
            score: wrongShowPenalty,
            isWinner: false,
          ),
        ];

        for (final p in game.players) {
          if (p.uid == winner.uid || p.uid == myUid) continue;
          roundResults.add(MultiplayerFinalResult(
            uid: p.uid,
            displayName: p.displayName,
            photoURL: p.photoURL,
            seatIndex: p.seatIndex,
            score: p.score > 0 ? p.score : (p.status == 'DROPPED' ? (game.firstDropPenalty > 0 ? game.firstDropPenalty : 20) : wrongShowPenalty),
            isWinner: false,
          ));
        }

        final intermediateGame = game.copyWith(
          players: players,
          openPile: openPile,
          finishCard: discardCard,
          declaringPlayerId: winner.uid,
          declaringPlayerName: winner.displayName,
          finalResults: roundResults,
          actionLog: actionLog,
        );

        final finalizedGame = _finalizeGameResults(intermediateGame);

        _mockGames[gameId] = finalizedGame;
        _getOrCreateGameController(gameId).add(finalizedGame);


        return {
          'isValid': false,
          'status': finalizedGame.status,
          'finalResults': finalizedGame.finalResults.map((r) => r.toJson()).toList(),
          'message': 'Wrong Show! Invalid declaration: ${valRes.errorMessage}. Penalized $wrongShowPenalty pts.' +
              (finalizedGame.status == 'COMPLETED'
                  ? ' Match completed: ${winner.displayName} wins!'
                  : ' Round ${game.currentRound} ended: ${winner.displayName} wins round!'),
        };
      }

      // More than 1 active player remains: advance turn to next active player in sequential circular seat order!
      TablePlayer? nextPlayer;
      for (int i = 1; i < players.length; i++) {
        final candidate = players[(pIdx + i) % players.length];
        if (candidate.status == 'ACTIVE') {
          nextPlayer = candidate;
          break;
        }
      }
      nextPlayer ??= remainingActive.first;

      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'TURN_ADVANCED',
        'playerId': nextPlayer.uid,
        'description': 'Turn passed to ${nextPlayer.displayName}.',
      });

      final turnTimerSec = game.turnTimerSeconds;
      final nextDeadline = turnTimerSec > 0 ? now.add(Duration(seconds: turnTimerSec + 5)) : null;

      final updatedGame = game.copyWith(
        players: players,
        openPile: openPile,
        currentTurnPlayerId: nextPlayer.uid,
        turnNumber: game.turnNumber + 1,
        phase: 'DRAW_PHASE',
        turnDeadline: nextDeadline,
        clearCardDrawnFromOpen: true,
        actionLog: actionLog,
      );

      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);


      return {
        'isValid': false,
        'message': 'Wrong Show! Invalid declaration: ${valRes.errorMessage}. Penalized $wrongShowPenalty points and eliminated. Game continues with remaining players.',
      };
    }
      },
    );
  }

  /// Opponent submits final hand during DECLARING phase to reduce penalty score
  Future<Map<String, dynamic>> submitFinalHand({
    required String gameId,
    required String myUid,
    int? expectedRound,
    required List<List<Card>> groups,
  }) async {
    if (isOnline) {
      return _gameAction(gameId, 'submitFinalHand', expectedRound: expectedRound, data: {'groups': groups.map((group) => group.map((card) => card.toInt()).toList()).toList()});
    }
    final game = _mockGames[gameId];
    if (game == null) throw Exception('Game not found');
    if (game.status != 'DECLARING') throw Exception('Game is not in declaration phase');

    final player = game.players.firstWhere((p) => p.uid == myUid,
        orElse: () => TablePlayer(uid: myUid, displayName: 'Player', photoURL: '', seatIndex: 0));

    // Dropped or eliminated players cannot submit cards; their penalties are already locked in
    if (player.status == 'DROPPED' || player.status == 'ELIMINATED') {
      throw Exception('Dropped or eliminated players do not submit cards.');
    }

    final now = DateTime.now();

    // Calculate deadwood score using GameEngine scoring rules
    final hasSeenJoker = game.hasPlayerOpenedJoker(myUid);
    final score = Scoring.calculateHandDeadwood(
      groups: groups,
      wildJoker: hasSeenJoker ? game.openJoker : null,
      maxPenalty: 80,
    );

    final playerResult = MultiplayerFinalResult(
      uid: myUid,
      displayName: player.displayName,
      photoURL: player.photoURL,
      seatIndex: player.seatIndex,
      score: score,
      isWinner: false,
    );

    final updatedSubmittedUids = List<String>.from(game.submittedPlayerUids);
    if (!updatedSubmittedUids.contains(myUid)) {
      updatedSubmittedUids.add(myUid);
    }

    final updatedResults = List<MultiplayerFinalResult>.from(game.finalResults.where((r) => r.uid != myUid));
    updatedResults.add(playerResult);

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'FINAL_HAND_SUBMITTED',
      'playerId': myUid,
      'description': '${player.displayName} submitted final hand with $score points.',
    });

    MultiplayerGameState updatedGame = game.copyWith(
      submittedPlayerUids: updatedSubmittedUids,
      finalResults: updatedResults,
      actionLog: actionLog,
    );

    // If all active players have submitted their hands, finalize game results immediately!
    final activePlayers = game.players.where((p) => p.status == 'ACTIVE').toList();
    if (activePlayers.every((p) => updatedSubmittedUids.contains(p.uid))) {
      updatedGame = _finalizeGameResults(updatedGame);
    }

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);


    return {
      'score': score,
      'isGameOver': updatedGame.status == 'COMPLETED',
    };
  }

  /// Authoritative server timeout check: if 30s declaration deadline expired, finalize game
  Future<void> checkDeclarationTimeout(String gameId) async {
    if (isOnline) {
      await _gameAction(gameId, 'tick', idempotent: false);
      return;
    }
    final game = _mockGames[gameId];
    if (game == null || game.status != 'DECLARING') return;
    if (game.declarationDeadline == null || DateTime.now().isBefore(game.declarationDeadline!)) return;

    final updatedGame = _finalizeGameResults(game);
    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);

  }

  MultiplayerGameState _finalizeGameResults(MultiplayerGameState game) {
    final now = DateTime.now();
    final results = List<MultiplayerFinalResult>.from(game.finalResults);
    final submittedUids = results.map((r) => r.uid).toSet();

    for (final p in game.players) {
      if (!submittedUids.contains(p.uid)) {
        int score = 80;
        if (p.status == 'DROPPED') {
          score = p.score; // Preserve exact drop penalty
        } else if (p.status == 'ELIMINATED') {
          score = (game.maxPenalty > 0) ? game.maxPenalty : 80;
        } else {
          final pHand = _mockPrivateHands['${game.gameId}_${p.uid}'] ?? [];
          if (pHand.isNotEmpty) {
            final hasSeenJoker = game.hasPlayerOpenedJoker(p.uid);
            final effectiveJoker = hasSeenJoker ? game.openJoker : null;
            score = HandPartitioner.calculateOptimalDeadwood(pHand, effectiveJoker,
              maxPenalty: game.maxPenalty);
          }
        }
        results.add(MultiplayerFinalResult(
          uid: p.uid,
          displayName: p.displayName,
          photoURL: p.photoURL,
          seatIndex: p.seatIndex,
          score: score,
          isWinner: false,
        ));
      }
    }

    final winnerId = game.declaringPlayerId;

    // Multi-round progression rules for Pool 101, Pool 201, and Best of 2 Deals
    final isPool101 = game.gameMode == 'Pool 101';
    final isPool201 = game.gameMode == 'Pool 201';
    final isPoolGame = isPool101 || isPool201;
    final isDealsGame = game.gameMode == 'Best of 2 Deals';
    final int elimLimit = isPool101 ? 101 : (isPool201 ? 201 : 9999);

    final roundScoresMap = <String, int>{};
    final cumulativeScoresMap = <String, int>{};

    for (final p in game.players) {
      int thisRoundScore = 80;
      if (p.uid == winnerId) {
        thisRoundScore = 0;
      } else {
        final existingRes = results.where((r) => r.uid == p.uid).toList();
        if (existingRes.isNotEmpty) {
          thisRoundScore = existingRes.first.score;
        } else if (p.status == 'DROPPED') {
          thisRoundScore = p.score > 0 ? p.score : 20;
        } else if (p.status == 'ELIMINATED') {
          thisRoundScore = (game.maxPenalty > 0) ? game.maxPenalty : 80;
        }
      }
      roundScoresMap[p.uid] = thisRoundScore;

      // Cumulative score across rounds
      int prevCumulative = 0;
      if (game.roundHistory.isNotEmpty) {
        final lastRoundResults = (game.roundHistory.last['results'] as List<dynamic>?) ?? [];
        for (final lr in lastRoundResults) {
          if (lr is Map && lr['uid'] == p.uid) {
            prevCumulative = (lr['cumulativeScore'] as int?) ?? 0;
            break;
          }
        }
      }
      final newCumulative = prevCumulative + thisRoundScore;
      cumulativeScoresMap[p.uid] = newCumulative;
    }

    // Build this round's record for roundHistory
    final thisRoundSummary = {
      'round': game.currentRound,
      'winnerUid': winnerId,
      'winnerName': game.declaringPlayerName ??
          (game.players.firstWhere((p) => p.uid == winnerId, orElse: () => game.players.first).displayName),
      'results': game.players.map((p) {
        final rScore = roundScoresMap[p.uid] ?? 0;
        final cScore = cumulativeScoresMap[p.uid] ?? rScore;
        final isElim = isPoolGame && cScore >= elimLimit;
        return {
          'uid': p.uid,
          'displayName': p.displayName,
          'roundScore': rScore,
          'cumulativeScore': cScore,
          'isEliminated': isElim,
        };
      }).toList(),
    };

    final updatedRoundHistory = List<Map<String, dynamic>>.from(game.roundHistory);
    updatedRoundHistory.add(thisRoundSummary);

    // Check whether the entire tournament/match is finished
    bool isMatchComplete = false;
    String? tournamentWinnerId;

    if (!isPoolGame && !isDealsGame) {
      // Points Rummy: Single-round game completes immediately
      isMatchComplete = true;
      tournamentWinnerId = winnerId;
    } else if (isDealsGame) {
      // Deals Rummy: 2 deals total; player with lowest cumulative score wins
      if (game.currentRound >= 2) {
        isMatchComplete = true;
        TablePlayer? bestPlayer;
        int lowestScore = 999999;
        for (final p in game.players) {
          final c = cumulativeScoresMap[p.uid] ?? 999999;
          if (c < lowestScore) {
            lowestScore = c;
            bestPlayer = p;
          }
        }
        tournamentWinnerId = bestPlayer?.uid ?? winnerId;
      }
    } else if (isPoolGame) {
      // Pool Rummy: Non-eliminated players (where cumulative < elimLimit)
      final nonEliminated = game.players.where((p) => (cumulativeScoresMap[p.uid] ?? 0) < elimLimit).toList();
      if (nonEliminated.length <= 1) {
        isMatchComplete = true;
        tournamentWinnerId = nonEliminated.isNotEmpty ? nonEliminated.first.uid : winnerId;
      }
    }

    final updatedPlayers = game.players.map((p) {
      final cScore = cumulativeScoresMap[p.uid] ?? p.score;
      final isElim = isPoolGame && cScore >= elimLimit;
      return p.copyWith(
        score: isPoolGame || isDealsGame ? cScore : (roundScoresMap[p.uid] ?? p.score),
        status: isElim ? 'ELIMINATED' : 'ACTIVE',
      );
    }).toList();

    final updatedFinalResults = game.players.map((p) {
      final roundScore = roundScoresMap[p.uid] ?? 0;
      final cumScore = cumulativeScoresMap[p.uid] ?? roundScore;
      final isRoundWinner = p.uid == (isMatchComplete ? tournamentWinnerId : winnerId);
      return MultiplayerFinalResult(
        uid: p.uid,
        displayName: p.displayName,
        photoURL: p.photoURL,
        seatIndex: p.seatIndex,
        score: isPoolGame || isDealsGame ? cumScore : roundScore,
        isWinner: isRoundWinner,
      );
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);

    if (!isMatchComplete) {
      // Advance to ROUND_OVER, show deal scores, and automatically queue next round
      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'ROUND_CONCLUDED',
        'description': 'Round ${game.currentRound} finished. Cumulative scores updated. Next round dealing automatically in 6s.',
      });

      final nextRoundStart = now.add(const Duration(seconds: 6));
      final roundOverGame = game.copyWith(
        status: 'ROUND_OVER',
        players: updatedPlayers,
        finalResults: updatedFinalResults,
        roundHistory: updatedRoundHistory,
        actionLog: actionLog,
        nextRoundStartTime: nextRoundStart,
      );

      // Automatic server timer to deal the next round (Mock mode)
      _roundTransitionTimer?.cancel();
      _roundTransitionTimer = Timer(const Duration(seconds: 6), () {
        startNextRound(game.gameId);
      });

      return roundOverGame;
    }

    // Match Complete (Tournament Finished)
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'GAME_COMPLETED',
      'playerId': tournamentWinnerId,
      'description': 'Tournament completed! Overall winner: ${updatedPlayers.firstWhere((p) => p.uid == tournamentWinnerId, orElse: () => updatedPlayers.first).displayName} 👑',
    });

    return game.copyWith(
      status: 'COMPLETED',
      winnerPlayerId: tournamentWinnerId,
      players: updatedPlayers,
      finalResults: updatedFinalResults,
      roundHistory: updatedRoundHistory,
      actionLog: actionLog,
      endedAt: now,
    );
  }

  /// Deals the next round in a multi-round game (Pool 101, Pool 201, Best of 2 Deals)
  Future<void> startNextRound(String gameId, {int? expectedRound}) async {
    if (isOnline) {
      await _gameAction(gameId, 'nextRound', expectedRound: expectedRound, idempotent: false);
      return;
    }
    MultiplayerGameState? game = _mockGames[gameId];
    if (game == null || game.status != 'ROUND_OVER') return;
    final activeGame = game;

    final now = DateTime.now();

    // Determine surviving non-eliminated players
    final survivingPlayers = activeGame.players.where((p) => p.status != 'ELIMINATED').toList();
    if (survivingPlayers.length <= 1) {
      final updatedGame = activeGame.copyWith(
        status: 'COMPLETED',
        winnerPlayerId: survivingPlayers.isNotEmpty ? survivingPlayers.first.uid : activeGame.winnerPlayerId,
        endedAt: now,
      );
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
      return;
    }

    // Rotate dealer among surviving players
    final currentDealerIdx = activeGame.players.indexWhere((p) => p.uid == activeGame.dealerPlayerId);
    int nextDealerIdx = (currentDealerIdx >= 0 ? currentDealerIdx + 1 : 0) % activeGame.players.length;
    while (activeGame.players[nextDealerIdx].status == 'ELIMINATED') {
      nextDealerIdx = (nextDealerIdx + 1) % activeGame.players.length;
    }
    final nextDealer = activeGame.players[nextDealerIdx];

    // First turn goes to player immediately after dealer
    int firstTurnIdx = (nextDealerIdx + 1) % activeGame.players.length;
    while (activeGame.players[firstTurnIdx].status == 'ELIMINATED') {
      firstTurnIdx = (firstTurnIdx + 1) % activeGame.players.length;
    }
    final firstTurnPlayer = activeGame.players[firstTurnIdx];

    // Deal cards: 2 players = 1 deck (54 cards), 3+ players = 2 decks (108 cards)
    final numDecks = activeGame.players.length <= 2 ? 1 : 2;
    final deck = Deck.initialize(numDecks);
    final allCards = List<Card>.from(deck.cards);

    final openJoker = allCards.removeLast();
    final effectiveWildRank = JokerUtils.getEffectiveWildRank(openJoker)?.name ?? 'ace';

    final playerHands = <String, List<Card>>{};
    for (final p in activeGame.players) {
      if (p.status != 'ELIMINATED') {
        final hand = <Card>[];
        for (int i = 0; i < 13; i++) {
          hand.add(allCards.removeLast());
        }
        playerHands[p.uid] = hand;
        _mockPrivateHands['${gameId}_${p.uid}'] = hand;
      } else {
        _mockPrivateHands['${gameId}_${p.uid}'] = [];
      }
    }

    final firstOpenCard = allCards.removeLast();
    final closedDeckInts = allCards.map((c) => c.toInt()).toList();

    // Restore dropped players back to ACTIVE for the new round
    final updatedPlayers = activeGame.players.map((p) {
      if (p.status == 'ELIMINATED') {
        return p.copyWith(cardCount: 0, turnsPlayed: 0);
      }
      return p.copyWith(
        status: 'ACTIVE',
        cardCount: 13,
        turnsPlayed: 0,
      );
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(activeGame.actionLog);
    final nextRoundNum = activeGame.currentRound + 1;
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'ROUND_STARTED',
      'playerId': nextDealer.uid,
      'description': 'Round $nextRoundNum started. Dealer: ${nextDealer.displayName}. First turn: ${firstTurnPlayer.displayName}.',
    });

    final updatedGame = activeGame.copyWith(
      status: 'IN_PROGRESS',
      phase: 'DRAW_PHASE',
      currentRound: nextRoundNum,
      currentTurnPlayerId: firstTurnPlayer.uid,
      turnNumber: 0,
      turnDeadline: activeGame.turnTimerSeconds > 0 ? now.add(Duration(seconds: activeGame.turnTimerSeconds + 5)) : null,
      dealerPlayerId: nextDealer.uid,
      openJoker: openJoker,
      effectiveWildRank: effectiveWildRank,
      openPile: [firstOpenCard],
      closedDeck: closedDeckInts,
      closedDeckRemaining: closedDeckInts.length,
      clearCardDrawnFromOpen: true,
      openedJokerPlayerUids: [],
      clearDeclarer: true,
      clearDeclarationDeadline: true,
      clearFinishCard: true,
      submittedPlayerUids: [],
      finalResults: [],
      clearWinner: true,
      clearNextRoundStartTime: true,
      players: updatedPlayers,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);

  }

  // --------------- Connection & Turn Timeout Management ---------------

  /// Updates player heartbeat timestamp and marks them connected
  Future<void> recordPlayerHeartbeat({required String gameId, required String uid}) async {
    if (isOnline) {
      await _gameAction(gameId, 'heartbeat', idempotent: false);
      return;
    }
    final now = DateTime.now();

    final mock = _mockGames[gameId];
    if (mock != null) {
      final updated = mock.players.map((p) {
        if (p.uid == uid) {
          return p.copyWith(connected: true, clearDisconnectedAt: true, lastHeartbeat: now);
        }
        return p;
      }).toList();
      final updatedGame = mock.copyWith(players: updated);
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
    }
  }

  /// Explicitly marks a player as disconnected and sets their disconnectedAt timer
  Future<void> markPlayerDisconnected({required String gameId, required String uid}) async {
    if (isOnline) {
      await _gameAction(gameId, 'disconnect', idempotent: false);
      return;
    }
    final now = DateTime.now();

    final mock = _mockGames[gameId];
    if (mock != null) {
      final updated = mock.players.map((p) {
        if (p.uid == uid) {
          return p.copyWith(connected: false, disconnectedAt: p.disconnectedAt ?? now);
        }
        return p;
      }).toList();
      final updatedGame = mock.copyWith(players: updated);
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
    }
  }

  /// Checks for any player disconnected >= 180 seconds (3 minutes) and eliminates them
  Future<void> checkDisconnections(String gameId) async {
    if (isOnline) {
      await _gameAction(gameId, 'tick', idempotent: false);
      return;
    }
    final now = DateTime.now();


    // Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null || game.isCompleted) return;

    bool changed = false;
    final players = List<TablePlayer>.from(game.players);
    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    bool advanceTurn = false;

    for (int i = 0; i < players.length; i++) {
      final p = players[i];
      if (p.status == 'ACTIVE') {
        if (!p.connected && p.disconnectedAt != null) {
          final diff = now.difference(p.disconnectedAt!).inSeconds;
          if (diff >= 180) {
            players[i] = p.copyWith(status: 'ELIMINATED', score: 80);
            changed = true;
            actionLog.add({
              'seq': actionLog.length + 1,
              'timestamp': now.toIso8601String(),
              'type': 'PLAYER_ELIMINATED',
              'playerId': p.uid,
              'description': '${p.displayName} eliminated (disconnected > 3 mins). Score: 80.',
            });

            if (game.currentTurnPlayerId == p.uid) {
              advanceTurn = true;
            }
          }
        }
      }
    }

    if (!changed) return;

    final activePlayers = players.where((p) => p.status == 'ACTIVE' || p.status == 'DECLARED').toList();
    if (activePlayers.length == 1) {
      final winner = activePlayers.first;
      final finalResults = players.map((p) {
        final isWin = p.uid == winner.uid;
        return MultiplayerFinalResult(
          uid: p.uid,
          displayName: p.displayName,
          photoURL: p.photoURL,
          seatIndex: p.seatIndex,
          score: isWin ? 0 : 80,
          isWinner: isWin,
        );
      }).toList();

      final updatedGame = game.copyWith(
        status: 'COMPLETED',
        winnerPlayerId: winner.uid,
        players: players,
        finalResults: finalResults,
        actionLog: actionLog,
        endedAt: now,
      );
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
      return;
    }

    String nextPlayerId = game.currentTurnPlayerId;
    int nextTurnNumber = game.turnNumber;
    DateTime? nextDeadline = game.turnDeadline;

    if (advanceTurn && activePlayers.isNotEmpty) {
      nextPlayerId = activePlayers.first.uid;
      nextTurnNumber = game.turnNumber + 1;
      nextDeadline = now.add(const Duration(seconds: 35));
    }

    final updatedGame = game.copyWith(
      players: players,
      actionLog: actionLog,
      currentTurnPlayerId: nextPlayerId,
      turnNumber: nextTurnNumber,
      phase: advanceTurn ? 'DRAW_PHASE' : game.phase,
      turnDeadline: nextDeadline,
      clearCardDrawnFromOpen: advanceTurn,
    );
    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);
  }

  /// Forces turn advancement when a player exceeds their turn deadline.
  /// After 1 miss (timeout), the player is eliminated with their current score.
  /// A card is picked from the closed deck and dropped into the open pile (or the drawn card is discarded).
  ///
  /// Timer-driven: at most one tick per game waits in the action queue at a time
  /// (de-duplicated), and a tick whose [expectedRound]/[expectedTurnNumber] no
  /// longer match the latest known game state is dropped as stale.
  Future<void> forceAdvanceTurnOnTimeout(String gameId, {int? expectedRound, int? expectedTurnNumber}) {
    return actionQueue.enqueue<void>(
      actionType: 'TURN_TIMEOUT',
      dedupeKey: 'TURN_TIMEOUT_$gameId',
      task: () async {
    final known = _mockGames[gameId];
    if (known != null &&
        ((expectedRound != null && known.currentRound != expectedRound) ||
         (expectedTurnNumber != null && known.turnNumber != expectedTurnNumber))) {
      debugPrint('[MultiplayerService] Dropping stale TURN_TIMEOUT tick for $gameId');
      return;
    }
    if (isOnline) {
      await _gameAction(gameId, 'tick', idempotent: false);
      return;
    }
    final now = syncedServerNow;


    // Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null || game.status != 'IN_PROGRESS') return;
    if (game.turnDeadline == null || now.isBefore(game.turnDeadline!.add(const Duration(seconds: 1)))) {
      return;
    }

    final players = List<TablePlayer>.from(game.players);
    final pIdx = players.indexWhere((p) => p.uid == game.currentTurnPlayerId);
    if (pIdx < 0) return;

    List<int> closedDeck = List<int>.from(game.closedDeck);
    List<Card> openPile = List<Card>.from(game.openPile);

    if (game.phase == 'DRAW_PHASE' && closedDeck.isNotEmpty) {
      final cardInt = closedDeck.removeLast();
      openPile.add(Card.fromInt(cardInt));
    } else if (game.phase == 'DISCARD_PHASE') {
      final hand = _mockPrivateHands['${gameId}_${game.currentTurnPlayerId}'] ?? [];
      if (hand.length > 13) {
        final dropped = hand.removeLast();
        openPile.add(dropped);
      }
    }

    final timedOutPlayer = players[pIdx];
    final currentMisses = timedOutPlayer.misses;
    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);

    if (currentMisses < 2) {
      final newMisses = currentMisses + 1;
      players[pIdx] = timedOutPlayer.copyWith(misses: newMisses, turnsPlayed: timedOutPlayer.turnsPlayed + 1);

      // Advance to next active player in clockwise circular seat order
      final nextPlayerId = resolveNextActiveSeatPlayer(players, game.currentTurnPlayerId);
      final nextPlayer = players.firstWhere((p) => p.uid == nextPlayerId, orElse: () => players.first);

      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'TURN_TIMEOUT',
        'playerId': game.currentTurnPlayerId,
        'description': '${timedOutPlayer.displayName} missed turn ($newMisses/3 chances used). Card auto-discarded. Turn passed to ${nextPlayer.displayName}.',
      });

      final turnTimerSec = game.turnTimerSeconds;
      final nextDeadline = turnTimerSec > 0 ? now.add(Duration(seconds: turnTimerSec + 5)) : null;

      final updatedGame = game.copyWith(
        players: players,
        closedDeck: closedDeck,
        openPile: openPile,
        currentTurnPlayerId: nextPlayer.uid,
        turnNumber: game.turnNumber + 1,
        phase: 'DRAW_PHASE',
        turnDeadline: nextDeadline,
        clearCardDrawnFromOpen: true,
        actionLog: actionLog,
      );

      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
      return;
    }

    final elimScore = timedOutPlayer.score > 0 ? timedOutPlayer.score : 80;
    players[pIdx] = timedOutPlayer.copyWith(status: 'ELIMINATED', score: elimScore, misses: currentMisses + 1);
    final remainingActive = players.where((p) => p.status == 'ACTIVE').toList();

    if (remainingActive.length <= 1) {
      final winner = remainingActive.isNotEmpty ? remainingActive.first : players.first;
      final finalResults = players.map((p) {
        final isWin = p.uid == winner.uid;
        return MultiplayerFinalResult(
          uid: p.uid,
          displayName: p.displayName,
          photoURL: p.photoURL,
          seatIndex: p.seatIndex,
          score: isWin ? 0 : (p.score > 0 ? p.score : 80),
          isWinner: isWin,
        );
      }).toList();

      actionLog.add({
        'seq': actionLog.length + 1,
        'timestamp': now.toIso8601String(),
        'type': 'PLAYER_ELIMINATED',
        'playerId': game.currentTurnPlayerId,
        'description': '${timedOutPlayer.displayName} missed turn (exceeded 3 chances) and was eliminated. Score: $elimScore.',
      });

      actionLog.add({
        'seq': actionLog.length + 2,
        'timestamp': now.toIso8601String(),
        'type': 'GAME_COMPLETED',
        'description': '${winner.displayName} won the game as the last active player!',
      });

      final updatedGame = game.copyWith(
        players: players,
        closedDeck: closedDeck,
        openPile: openPile,
        status: 'COMPLETED',
        winnerPlayerId: winner.uid,
        finalResults: finalResults,
        endedAt: now,
        actionLog: actionLog,
      );
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
      return;
    }

    // Advance to next active player in clockwise circular seat order
    final nextPlayerId = resolveNextActiveSeatPlayer(players, game.currentTurnPlayerId);
    final nextPlayer = players.firstWhere((p) => p.uid == nextPlayerId, orElse: () => players.first);

    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'PLAYER_ELIMINATED',
      'playerId': game.currentTurnPlayerId,
      'description': '${timedOutPlayer.displayName} missed turn (exceeded 3 chances) and was eliminated. Turn advanced to ${nextPlayer.displayName}.',
    });

    final updatedGame = game.copyWith(
      players: players,
      closedDeck: closedDeck,
      closedDeckRemaining: closedDeck.length,
      openPile: openPile,
      currentTurnPlayerId: nextPlayer.uid,
      turnNumber: game.turnNumber + 1,
      phase: 'DRAW_PHASE',
      turnDeadline: game.turnTimerSeconds > 0 ? now.add(Duration(seconds: game.turnTimerSeconds + 5)) : null,
      clearCardDrawnFromOpen: true,
      actionLog: actionLog,
    );
    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);
      },
    );
  }

  /// Allows the table owner/host to conclude the game/tournament at any moment
  Future<void> endGameByHost({required String gameId, required String myUid}) async {
    if (isOnline) {
      await _gameAction(gameId, 'endGameByHost');
      return;
    }
    final now = DateTime.now();


    // Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null || game.status == 'COMPLETED') return;

    final isHost = game.players.any((p) => p.uid == myUid && p.isHost);
    if (!isHost) throw Exception('Only the table host can end the game.');

    final updatedPlayers = game.players.map((p) => p.copyWith(score: 0)).toList();
    final finalResults = game.players.map((p) {
      return MultiplayerFinalResult(
        uid: p.uid,
        displayName: p.displayName,
        photoURL: p.photoURL,
        seatIndex: p.seatIndex,
        score: 0,
        isWinner: false,
      );
    }).toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'HOST_ENDED_GAME',
      'playerId': myUid,
      'description': 'The table owner ended the game before completion. Match cancelled with 0 points for everyone.',
    });

    final updatedGame = game.copyWith(
      status: 'COMPLETED',
      clearWinner: true,
      clearDeclarer: true,
      players: updatedPlayers,
      finalResults: finalResults,
      endedAt: now,
      actionLog: actionLog,
    );

    _mockGames[gameId] = updatedGame;
    _getOrCreateGameController(gameId).add(updatedGame);
  }

  /// Host Remove / Kick Player from In-Progress Game
  Future<void> removePlayerByHost({
    required String gameId,
    required String hostUid,
    required String targetUid,
  }) async {
    if (isOnline) {
      await _gameAction(gameId, 'removePlayerByHost', data: {'targetUid': targetUid});
      return;
    }
    final now = DateTime.now();


    // Local / Offline Simulation
    final game = _mockGames[gameId];
    if (game == null || game.status == 'COMPLETED') return;

    final isHost = game.players.any((p) => p.uid == hostUid && p.isHost);
    if (!isHost) throw Exception('Only the table host can remove players.');

    final targetIdx = game.players.indexWhere((p) => p.uid == targetUid);
    if (targetIdx < 0) return;
    final players = List<TablePlayer>.from(game.players);
    players[targetIdx] = players[targetIdx].copyWith(status: 'ELIMINATED', score: 80);
    final remainingActive = players.where((p) => p.status == 'ACTIVE').toList();

    final actionLog = List<Map<String, dynamic>>.from(game.actionLog);
    actionLog.add({
      'seq': actionLog.length + 1,
      'timestamp': now.toIso8601String(),
      'type': 'HOST_REMOVED_PLAYER',
      'playerId': hostUid,
      'description': 'The table host removed ${players[targetIdx].displayName} from the game (80 pts penalty).',
    });

    if (remainingActive.length <= 1) {
      final winner = remainingActive.isNotEmpty ? remainingActive.first : players.first;
      final finalResults = players.map((p) {
        final isWin = p.uid == winner.uid;
        return MultiplayerFinalResult(
          uid: p.uid,
          displayName: p.displayName,
          photoURL: p.photoURL,
          seatIndex: p.seatIndex,
          score: isWin ? 0 : p.score,
          isWinner: isWin,
        );
      }).toList();

      final updatedGame = game.copyWith(
        status: 'COMPLETED',
        winnerPlayerId: winner.uid,
        finalResults: finalResults,
        players: players,
        endedAt: now,
        actionLog: actionLog,
      );
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
    } else {
      final wasTurn = game.currentTurnPlayerId == targetUid;
      TablePlayer? nextPlayer;
      if (wasTurn) {
        final nextPlayerId = resolveNextActiveSeatPlayer(players, targetUid);
        nextPlayer = players.firstWhere((p) => p.uid == nextPlayerId, orElse: () => players.first);
      }

      final turnTimerSec = game.turnTimerSeconds;
      final nextDeadline = turnTimerSec > 0 ? now.add(Duration(seconds: turnTimerSec + 5)) : null;

      final updatedGame = game.copyWith(
        players: players,
        currentTurnPlayerId: wasTurn ? nextPlayer!.uid : game.currentTurnPlayerId,
        turnNumber: wasTurn ? game.turnNumber + 1 : game.turnNumber,
        phase: wasTurn ? 'DRAW_PHASE' : game.phase,
        turnDeadline: wasTurn ? nextDeadline : game.turnDeadline,
        clearCardDrawnFromOpen: wasTurn ? true : false,
        actionLog: actionLog,
      );
      _mockGames[gameId] = updatedGame;
      _getOrCreateGameController(gameId).add(updatedGame);
    }
  }

  // --------------- Real-time Streams ---------------

  Stream<TableLobby> watchTable(String tableId) {
    if (FirebaseConfig.isInitialized && _firestore != null) {
      return _firestore!.collection('tables').doc(tableId).snapshots().map((snap) {
        if (snap.exists && snap.data() != null) {
          final lobby = TableLobby.fromJson(snap.data()!);
          _mockTables[tableId] = lobby;
          return lobby;
        }
        final mock = _mockTables[tableId];
        if (mock != null) return mock;
        throw Exception('Table no longer exists');
      });
    }
    return _watchLocal(_getOrCreateTableController(tableId).stream, () => _mockTables[tableId]);
  }

  Future<List<Map<String, dynamic>>> loadActionLog(
    String gameId, List<Map<String, dynamic>> recent,
  ) async {
    final firestore = _firestore;
    if (firestore == null) return recent;
    final snapshot = await firestore.collection('games').doc(gameId)
        .collection('actions').orderBy('seq').get();
    if (snapshot.docs.isEmpty) return recent;
    final bySeq = <int, Map<String, dynamic>>{
      for (final entry in recent)
        if (entry['seq'] is int) entry['seq'] as int: entry,
      for (final doc in snapshot.docs) doc.data()['seq'] as int: doc.data(),
    };
    final sorted = bySeq.keys.toList()..sort();
    return sorted.map((seq) => bySeq[seq]!).toList();
  }

  Stream<MultiplayerGameState> watchGame(String gameId, String myUid) {
    final firestore = _firestore;
    if (firestore == null) {
      return _watchLocal(_getOrCreateGameController(gameId).stream, () => _mockGames[gameId]).map((game) {
        final hand = _mockPrivateHands['${gameId}_$myUid'] ?? [];
        return game.copyWith(myHand: List<Card>.unmodifiable(hand));
      });
    }

    final gameRef = firestore.collection('games').doc(gameId);
    final privateHandRef = gameRef.collection('privateHands').doc(myUid);
    final controller = StreamController<MultiplayerGameState>();
    StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? gameSub;
    StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? handSub;
    Map<String, dynamic>? gameData;
    Map<String, dynamic>? handData;
    var cancelled = false;
    var hasEmitted = false;
    // Last hand that was confirmed consistent with the game doc (S7). Only reused
    // for players who are no longer seated/active, whose hand is not interactive.
    List<Card> lastConsistentCards = const [];
    int? lastRevealedJoker;

    void push(Map<String, dynamic> game, List<Card> cards, int? revealedJoker) {
      final view = MultiplayerGameState.fromJson({
        ...game,
        if (revealedJoker != null) 'openJoker': revealedJoker,
      }, myHand: cards);
      _mockGames[gameId] = view;
      hasEmitted = true;
      controller.add(view);
    }

    void emit() {
      final game = gameData;
      final hand = handData;
      if (game == null || controller.isClosed) return;
      final players = (game['players'] as List<dynamic>?) ?? const [];
      final own = players.whereType<Map>().where((player) => player['uid'] == myUid).firstOrNull;
      final handMatches = own != null && hand != null &&
          own['handVersion'] == hand['version'] && game['currentRound'] == hand['round'];
      if (handMatches) {
        // S7: the hand is only ever paired with the game doc revision that wrote it.
        final cards = (hand['cards'] as List<dynamic>).cast<int>().map(Card.fromInt).toList();
        final joker = hand['revealedJoker'] is int ? hand['revealedJoker'] as int : null;
        lastConsistentCards = List<Card>.unmodifiable(cards);
        lastRevealedJoker = joker;
        push(game, cards, joker);
        return;
      }
      // C13: a player who is no longer seated (removed by host, forfeited,
      // eliminated, or the game is over) must still receive game-doc updates so
      // the UI can show "removed"/game over instead of freezing.
      final notSeated = own == null || own['forfeited'] == true || own['status'] == 'ELIMINATED' ||
          game['status'] == 'COMPLETED';
      if (!notSeated) return; // wait for the matching hand revision
      final sameRound = hand == null || game['currentRound'] == hand['round'];
      push(game, own == null || !sameRound ? const [] : lastConsistentCards,
          own == null ? null : lastRevealedJoker);
    }

    void subscribe() {
      if (cancelled || gameSub != null) return;
      gameSub = gameRef.snapshots().listen((snapshot) {
        gameData = snapshot.data();
        emit();
      }, onError: controller.addError);
      handSub = privateHandRef.snapshots().listen((snapshot) {
        handData = snapshot.data();
        emit();
      }, onError: (Object error, StackTrace stack) {
        // A removed/unseated player may lose read access to their private hand;
        // keep streaming the game doc in that case instead of failing the stream.
        debugPrint('[MultiplayerService] Private hand stream error for $gameId: $error');
        handData = null;
        final players = (gameData?['players'] as List<dynamic>?) ?? const [];
        final own = players.whereType<Map>().where((player) => player['uid'] == myUid).firstOrNull;
        final seatedActive = own != null && own['forfeited'] != true && own['status'] != 'ELIMINATED';
        if (seatedActive && gameData?['status'] != 'COMPLETED') {
          controller.addError(error, stack);
        } else {
          emit();
        }
      });
    }

    controller.onListen = () async {
      // Migrates saved games from either old deck representation before reading.
      // C13: retry with backoff on ANY failure and subscribe to Firestore anyway, so a
      // single failed sync can never leave the table without live updates.
      const backoff = [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4),
        Duration(seconds: 8), Duration(seconds: 16)];
      for (var attempt = 0; ; attempt++) {
        Object? failure;
        StackTrace? failureStack;
        try {
          await _gameAction(gameId, 'sync', idempotent: false);
        } catch (error, stack) {
          failure = error;
          failureStack = stack;
        }
        if (cancelled) return;
        if (failure == null) {
          subscribe();
          return;
        }
        debugPrint('[MultiplayerService] Initial sync for $gameId failed (attempt ${attempt + 1}): $failure');
        // Still subscribe after the first failure; later retries run in the background.
        subscribe();
        // A game that doesn't exist or isn't ours won't fix itself: fail fast.
        final permanent = failure is FirebaseFunctionsException &&
            const {'not-found', 'permission-denied', 'invalid-argument', 'unauthenticated'}
                .contains(failure.code);
        if (permanent || attempt >= backoff.length) {
          if (!hasEmitted && !controller.isClosed) controller.addError(failure, failureStack);
          return;
        }
        await Future<void>.delayed(backoff[attempt]);
        if (cancelled) return;
      }
    };
    controller.onCancel = () async {
      cancelled = true;
      await gameSub?.cancel();
      await handSub?.cancel();
    };
    return controller.stream;
  }

  Stream<T> _watchLocal<T>(Stream<T> changes, T? Function() current) {
    return Stream.multi((controller) {
      final subscription = changes.listen(controller.add,
        onError: controller.addError, onDone: controller.close);
      controller.onCancel = subscription.cancel;
      final initial = current();
      if (initial != null) controller.add(initial);
    });
  }

  @visibleForTesting
  void setMockGame(MultiplayerGameState game) {
    _mockGames[game.gameId] = game;
    _getOrCreateGameController(game.gameId).add(game);
  }

  @visibleForTesting
  void setMockPrivateHand(String gameId, String uid, List<Card> hand) {
    _mockPrivateHands['${gameId}_$uid'] = List.from(hand);
  }

  MultiplayerGameState? getMockGame(String gameId) => _mockGames[gameId];

  StreamController<TableLobby> _getOrCreateTableController(String tableId) {
    return _tableControllers.putIfAbsent(tableId, () => StreamController<TableLobby>.broadcast());
  }

  StreamController<MultiplayerGameState> _getOrCreateGameController(String gameId) {
    return _gameControllers.putIfAbsent(gameId, () => StreamController<MultiplayerGameState>.broadcast());
  }

  void cleanupTable(String tableId) {
    _mockTablePasswords.remove(tableId);
    _tableControllers[tableId]?.close();
    _tableControllers.remove(tableId);
    _mockTables.remove(tableId);
  }

  void cleanupGame(String gameId) {
    _gameControllers[gameId]?.close();
    _gameControllers.remove(gameId);
    _mockGames.remove(gameId);
    _mockPrivateHands.removeWhere((key, _) => key.startsWith('${gameId}_'));
  }
}
