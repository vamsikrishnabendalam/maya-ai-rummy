import 'dart:math';

import '../models/game_state.dart';
import '../models/game_action.dart';
import '../models/player.dart';
import '../rules/declaration_validator.dart';
import '../rules/hand_partitioner.dart';

class StateMachine {
  static int _nextActivePlayerIndex(List<Player> players, int currentIndex) {
    for (int i = 1; i <= players.length; i++) {
      final nextIdx = (currentIndex + i) % players.length;
      if (players[nextIdx].status == PlayerStatus.ACTIVE) {
        return nextIdx;
      }
    }
    return (currentIndex + 1) % players.length;
  }

  static GameState process(GameState state, GameAction action) {
    if (state.phase == GamePhase.COMPLETE) {
      throw StateError('Game is already complete');
    }
    if (state.players.isEmpty || action.gameId != state.gameId) {
      throw StateError('Action does not belong to an active game');
    }

    if (action.playerId != state.currentPlayerId) {
      throw StateError('Not player\'s turn');
    }

    state = state.copyWith(players: state.players.map((player) => Player(
      id: player.id, hand: List.of(player.hand), score: player.score,
      status: player.status,
    )).toList());

    if (action is DrawFromClosedDeck) {
      if (state.phase != GamePhase.DRAW_PHASE) throw StateError('Not in draw phase');
      if (state.closedDeck.isEmpty) {
        if (state.openPile.length <= 1) {
          throw StateError('No cards available to recycle into the closed deck');
        }
        final top = state.openPile.removeLast();
        state.closedDeck.addAll(state.openPile);
        // The action and initial deal determine the recycle order for replay.
        final seed = state.closedDeck.fold<int>(state.turnNumber,
          (value, card) => (value * 31 + card.toInt()) & 0x7fffffff);
        state.closedDeck.shuffle(Random(seed));
        state.openPile
          ..clear()
          ..add(top);
      }
      final card = state.closedDeck.removeLast();
      var p = state.players.firstWhere((p) => p.id == action.playerId);
      p.hand.add(card);
      return state.copyWith(
        phase: GamePhase.DISCARD_PHASE,
        closedDeck: state.closedDeck,
        openPile: state.openPile,
        players: state.players,
        clearCardDrawnFromOpenThisTurn: true,
      );
    } 
    
    if (action is DrawFromOpenDeck) {
      if (state.phase != GamePhase.DRAW_PHASE) throw StateError('Not in draw phase');
      if (state.openPile.isEmpty) throw StateError('Open pile is empty');
      var card = state.openPile.removeLast();
      var p = state.players.firstWhere((p) => p.id == action.playerId);
      p.hand.add(card);
      return state.copyWith(
        phase: GamePhase.DISCARD_PHASE,
        openPile: state.openPile,
        players: state.players,
        cardDrawnFromOpenThisTurn: card,
      );
    }

    if (action is DiscardCard) {
      if (state.phase != GamePhase.DISCARD_PHASE) throw StateError('Not in discard phase');
      if (state.cardDrawnFromOpenThisTurn != null && state.cardDrawnFromOpenThisTurn == action.card) {
        throw StateError('Cannot discard the card drawn from the open pile in the same turn');
      }
      var p = state.players.firstWhere((p) => p.id == action.playerId);
      if (!p.hand.contains(action.card)) throw StateError('Card not in hand');
      p.hand.remove(action.card);
      state.openPile.add(action.card);
      
      int nextIdx = _nextActivePlayerIndex(state.players, state.currentPlayerIndex);
      return state.copyWith(
        phase: GamePhase.DRAW_PHASE,
        currentPlayerIndex: nextIdx,
        turnNumber: state.turnNumber + 1,
        players: state.players,
        openPile: state.openPile,
        clearCardDrawnFromOpenThisTurn: true,
      );
    }

    if (action is DeclareHand) {
      final declaringPlayer = state.players.firstWhere((p) => p.id == action.playerId);
      if (state.phase != GamePhase.DISCARD_PHASE || declaringPlayer.hand.length != 14) {
        throw StateError('Draw a card before declaring');
      }
      final submitted = action.groups.expand((group) => group).toList();
      final shown = submitted.toSet();
      if (submitted.length != 13 || shown.length != 13 || !declaringPlayer.hand.toSet().containsAll(shown)) {
        throw StateError('Declaration must account for thirteen dealt cards');
      }
      final finish = declaringPlayer.hand.singleWhere((card) => !shown.contains(card));
      declaringPlayer.hand.remove(finish);
      state.openPile.add(finish);
      final wildJoker = state.wildJoker;

      final valResult = DeclarationValidator().validate(action.groups, wildJoker);

      if (valResult.isValid) {
        declaringPlayer.score = 0;
        declaringPlayer.status = PlayerStatus.DECLARED;

        // Calculate scores for remaining players using authentic Indian Rummy meld partitioning
        for (final p in state.players) {
          if (p.id != declaringPlayer.id && p.status == PlayerStatus.ACTIVE) {
            p.score = HandPartitioner.calculateOptimalDeadwood(p.hand, wildJoker);
          }
        }

        return state.copyWith(
          phase: GamePhase.COMPLETE,
          players: state.players,
          clearCardDrawnFromOpenThisTurn: true,
        );
      } else {
        // Invalid declaration penalty: official Indian Rummy penalty is 80 points
        declaringPlayer.score = 80;
        declaringPlayer.status = PlayerStatus.DROPPED;

        final activePlayers = state.players.where((p) => p.status == PlayerStatus.ACTIVE).toList();
        if (activePlayers.length <= 1) {
          if (activePlayers.isNotEmpty) {
            activePlayers.first.score = 0;
          }
          return state.copyWith(
            phase: GamePhase.COMPLETE,
            players: state.players,
            clearCardDrawnFromOpenThisTurn: true,
          );
        }

        // Turn passes to next active player
        int nextIdx = _nextActivePlayerIndex(state.players, state.currentPlayerIndex);
        return state.copyWith(
          phase: GamePhase.DRAW_PHASE,
          currentPlayerIndex: nextIdx,
          turnNumber: state.turnNumber + 1,
          players: state.players,
          clearCardDrawnFromOpenThisTurn: true,
        );
      }
    }

    if (action is DropGame) {
      if (state.phase != GamePhase.DRAW_PHASE) throw StateError('Drop before drawing');
      final droppingPlayer = state.players.firstWhere((p) => p.id == action.playerId);
      droppingPlayer.status = PlayerStatus.DROPPED;
      droppingPlayer.score = action.type == DropType.FIRST_DROP ? 20 : 40;

      final activePlayers = state.players.where((p) => p.status == PlayerStatus.ACTIVE).toList();
      if (activePlayers.length <= 1) {
        if (activePlayers.isNotEmpty) {
          activePlayers.first.score = 0;
        }
        return state.copyWith(
          phase: GamePhase.COMPLETE,
          players: state.players,
        );
      }

      int nextIdx = _nextActivePlayerIndex(state.players, state.currentPlayerIndex);
      return state.copyWith(
        phase: GamePhase.DRAW_PHASE,
        currentPlayerIndex: nextIdx,
        turnNumber: state.turnNumber + 1,
        players: state.players,
      );
    }

    return state;
  }
}
