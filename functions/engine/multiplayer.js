const { randomInt } = require('node:crypto');
const {
  cardFromInt, createShuffledDeck, getEffectiveWildRank, hasPureSequenceInHand,
  validateDeclaration, evaluatePartitions, scoreGroups, calculateLoserScore,
  getCardDeadwoodValue,
} = require('./rummyRules');

const LEASE_MS = 180_000;
const TURN_GRACE_MS = 4_000;
const iso = ms => new Date(ms).toISOString();
const timestamp = value => value?.toMillis ? value.toMillis() : Date.parse(value);
const active = players => players.filter(player => player.status === 'ACTIVE');
const seatOrder = (a, b) => a.seatIndex - b.seatIndex;

class GameError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

function requireState(condition, message, code = 'failed-precondition') {
  if (!condition) throw new GameError(code, message);
}

function cardId(value) {
  const id = typeof value === 'number' ? value : value?.intVal ?? value?.val;
  requireState(Number.isInteger(id) && id >= 0 && id < 108, 'Invalid card identity.', 'invalid-argument');
  return id;
}

function playerAfter(players, seat) {
  const ordered = [...players].sort(seatOrder);
  return ordered.find(player => player.seatIndex > seat) || ordered[0];
}

function append(game, now, type, description, playerId, card) {
  const log = game.actionLog || [];
  const record = { seq: (log.at(-1)?.seq || 0) + 1, timestamp: iso(now), type, description };
  if (playerId) record.playerId = playerId;
  if (card != null) record.card = card;
  game.actionLog = [...log.slice(-511), record];
}

// Tables with "no limit" (turnTimerSeconds 0) still get a hidden server cap, so an idle but
// connected player cannot freeze the match forever. The UI keeps showing "no limit".
const NO_LIMIT_TURN_CAP_SECONDS = 120;

function deadline(game, now) {
  const seconds = game.turnTimerSeconds > 0 ? game.turnTimerSeconds + 5 : NO_LIMIT_TURN_CAP_SECONDS;
  return iso(now + seconds * 1000);
}

function wakeAt(game) {
  if (game.status === 'DECLARING') return game.declarationDeadline;
  if (game.status === 'ROUND_OVER') return game.nextRoundStartTime;
  if (game.status !== 'IN_PROGRESS') return null;
  const times = active(game.players).map(player =>
    timestamp(player.lastHeartbeat || game.startedAt || game.createdAt) + LEASE_MS);
  if (game.turnDeadline) times.push(timestamp(game.turnDeadline) + TURN_GRACE_MS);
  const next = Math.min(...times.filter(Number.isFinite));
  return Number.isFinite(next) ? iso(next) : null;
}

function newDeal(game, hands, deck, now, first, shoe = null) {
  const seated = game.players.filter(player => !player.forfeited && (first || player.status !== 'ELIMINATED'));
  const previousDealer = game.players.find(player => player.uid === game.dealerPlayerId);
  const dealer = first ? [...seated].sort(seatOrder).at(-1) : playerAfter(seated, previousDealer?.seatIndex ?? -1);
  const remaining = shoe ? [...shoe] : createShuffledDeck(seated.length).map(cardId);
  deck.joker = remaining.pop();
  for (const player of game.players) {
    if (!seated.includes(player)) {
      player.cardCount = 0;
      hands[player.uid] = { cards: [] };
      continue;
    }
    hands[player.uid] = {
      cards: remaining.splice(-13).reverse(),
    };
    Object.assign(player, {
      status: 'ACTIVE', misses: 0, turnsPlayed: 0, cardCount: 13,
      lastHeartbeat: player.lastHeartbeat || iso(now),
    });
  }
  Object.assign(game, {
    currentRound: first ? 1 : game.currentRound + 1,
    status: 'IN_PROGRESS', phase: 'DRAW_PHASE', turnNumber: 0,
    currentTurnPlayerId: playerAfter(seated, dealer.seatIndex).uid,
    dealerPlayerId: dealer.uid, openPile: [remaining.pop()],
    openJoker: game.jokerMode === 'CLOSED' ? null : deck.joker,
    effectiveWildRank: game.jokerMode === 'CLOSED' ? null : getEffectiveWildRank(cardFromInt(deck.joker)),
    openedJokerPlayerUids: [], cardDrawnFromOpenThisTurn: null, finishCard: null,
    submittedPlayerUids: [], finalResults: [], winnerPlayerId: null,
    declaringPlayerId: null, declaringPlayerName: null,
    declarationDeadline: null, nextRoundStartTime: null, turnDeadline: deadline(game, now),
    closedDeckRemaining: remaining.length,
  });
  deck.hiddenCards = remaining;
  append(game, now, first ? 'GAME_STARTED' : 'ROUND_STARTED',
    `Round ${game.currentRound} dealt. ${dealer.displayName} is the dealer.`);
  return allHandChanges(game);
}

function allHandChanges(game) {
  return game.players.map(player => player.uid);
}

function shuffle(cards) {
  for (let i = cards.length - 1; i > 0; i--) {
    const j = randomInt(i + 1);
    [cards[i], cards[j]] = [cards[j], cards[i]];
  }
  return cards;
}

function stockDraw(game, deck) {
  if (!deck.hiddenCards.length && game.openPile.length > 1) {
    deck.hiddenCards = shuffle(game.openPile.splice(0, game.openPile.length - 1));
  }
  const card = deck.hiddenCards.pop();
  game.closedDeckRemaining = deck.hiddenCards.length;
  return card;
}

function advance(game, player, now) {
  game.currentTurnPlayerId = playerAfter(active(game.players), player.seatIndex)?.uid || '';
  game.turnNumber++;
  game.phase = 'DRAW_PHASE';
  game.turnDeadline = deadline(game, now);
  game.cardDrawnFromOpenThisTurn = null;
}

function jokerFor(game, deck, uid) {
  return game.jokerMode !== 'CLOSED' || game.openedJokerPlayerUids.includes(uid)
    ? cardFromInt(deck.joker) : null;
}

function reveal(game, deck, hands, player, now) {
  game.openedJokerPlayerUids.push(player.uid);
  hands[player.uid].revealedJoker = deck.joker;
  append(game, now, 'CLOSED_JOKER_OPENED', `${player.displayName} unlocked the Closed Joker.`, player.uid);
}

function groupedCards(groups, expected) {
  requireState(Array.isArray(groups) && groups.length <= 13, 'Groups are required.', 'invalid-argument');
  const ids = groups.map(group => {
    requireState(Array.isArray(group) && group.length <= 13, 'Invalid card group.', 'invalid-argument');
    return group.map(cardId);
  });
  const flat = ids.flat();
  requireState(flat.length === expected.length && new Set(flat).size === flat.length &&
    flat.every(card => expected.includes(card)), 'Groups must contain exactly the cards in your dealt hand.', 'invalid-argument');
  return ids.map(group => group.map(cardFromInt));
}

function result(player, score, winner) {
  const { uid, displayName, photoURL = '', seatIndex } = player;
  return { uid, displayName, photoURL, seatIndex, score, isWinner: uid === winner };
}

function settleRound(game, deck, hands, winner, now) {
  const scores = new Map(game.finalResults.map(entry => [entry.uid, entry.score]));
  const history = game.roundHistory || [];
  const previous = new Map((history.at(-1)?.results || []).map(entry => [entry.uid, entry.cumulativeScore]));
  const cap = game.maxPenalty;
  const limit = game.gameMode === 'Pool 101' ? 101 : game.gameMode === 'Pool 201' ? 201 : Infinity;
  const deals = game.gameMode === 'Best of 2 Deals';
  const pool = Number.isFinite(limit);
  const roundResults = game.players.map(player => {
    let score = scores.get(player.uid);
    if (player.uid === winner?.uid) score = 0;
    else if (player.status === 'DROPPED' || player.status === 'WRONG_SHOW') score = player.roundPenalty;
    else if (player.status === 'ELIMINATED') score = player.roundPenalty ?? 0;
    if (score == null) {
      const cards = hands[player.uid]?.cards || [];
      score = cards.length ? calculateLoserScore(cards, jokerFor(game, deck, player.uid), cap) : cap;
    }
    const cumulativeScore = score + (previous.get(player.uid) || 0);
    const isEliminated = player.forfeited === true || cumulativeScore >= limit;
    player.score = pool || deals ? cumulativeScore : score;
    player.status = isEliminated ? 'ELIMINATED' : 'ACTIVE';
    delete player.roundPenalty;
    return { uid: player.uid, displayName: player.displayName, roundScore: score, cumulativeScore, isEliminated };
  });
  game.roundHistory = [...history, {
    round: game.currentRound, winnerUid: winner?.uid || null,
    winnerName: winner?.displayName || '', declaringUid: game.declaringPlayerId || null,
    results: roundResults,
  }];
  const remaining = game.players.filter(player => player.status !== 'ELIMINATED');
  const complete = (!pool && !deals) || remaining.length < 2 || (deals && game.currentRound >= 2);
  let matchWinner = winner;
  if (complete && (deals || pool)) {
    matchWinner = [...remaining].sort((a, b) => a.score - b.score || seatOrder(a, b))[0];
  }
  game.finalResults = game.players.map(player => result(player, player.score, (complete ? matchWinner : winner)?.uid));
  game.status = complete ? 'COMPLETED' : 'ROUND_OVER';
  game.winnerPlayerId = complete ? matchWinner?.uid || null : null;
  game.endedAt = complete ? iso(now) : null;
  game.nextRoundStartTime = complete ? null : iso(now + 6000);
  game.turnDeadline = null;
  game.declarationDeadline = null;
  append(game, now, complete ? 'GAME_COMPLETED' : 'ROUND_CONCLUDED',
    complete ? 'Match finished.' : `Round ${game.currentRound} finished. Next deal in 6 seconds.`);
}

// A coin match counts as "untouched" only in the first seconds after the deal, before any
// draw: long enough to cover a lobby leave racing the start, too short to use as a free redeal.
const UNTOUCHED_WINDOW_MS = 10_000;
function untouched(game, now) {
  return game.status === 'IN_PROGRESS' && game.currentRound === 1 && game.turnNumber === 0 &&
    game.phase === 'DRAW_PHASE' && now - timestamp(game.startedAt || game.createdAt) <= UNTOUCHED_WINDOW_MS;
}

function cancelMatch(game, now, uid, description) {
  game.status = 'COMPLETED';
  game.endedAt = iso(now);
  game.turnDeadline = game.declarationDeadline = game.nextRoundStartTime = null;
  game.winnerPlayerId = null;
  game.declaringPlayerId = game.declaringPlayerName = null;
  game.finalResults = game.players.map(entry => result(entry, 0, null));
  for (const entry of game.players) entry.score = 0;
  append(game, now, 'HOST_ENDED_GAME', description, uid);
  return { changed: [], cancelled: true };
}

// Takes a player out of the match: their extra card goes back to the open pile, they are
// eliminated for the round and never dealt in again (forfeited).
function forfeitPlayer(game, deck, hands, target, now, description) {
  const isCurrent = game.status === 'IN_PROGRESS' && game.currentTurnPlayerId === target.uid;
  const changed = isCurrent && removeExtraCard(game, hands[target.uid], jokerFor(game, deck, target.uid)) ? [target.uid] : [];
  target.cardCount = hands[target.uid].cards.length;
  Object.assign(target, { status: 'ELIMINATED', roundPenalty: game.maxPenalty, forfeited: true });
  append(game, now, 'PLAYER_ELIMINATED', description, target.uid);
  return { changed, isCurrent };
}

function removeExtraCard(game, hand, joker) {
  if (hand.cards.length <= 13) return false;
  const allowed = hand.cards.filter(card => card !== game.cardDrawnFromOpenThisTurn);
  allowed.sort((a, b) => getCardDeadwoodValue(cardFromInt(b), joker) - getCardDeadwoodValue(cardFromInt(a), joker));
  const card = allowed[0];
  requireState(card != null, 'No legal discard available.');
  hand.cards.splice(hand.cards.indexOf(card), 1);
  game.openPile.push(card);
  return true;
}

function tick(game, deck, hands, now) {
  if (game.status === 'ROUND_OVER' && timestamp(game.nextRoundStartTime) <= now) {
    return newDeal(game, hands, deck, now, false);
  }
  if (game.status === 'DECLARING' && timestamp(game.declarationDeadline) <= now) {
    settleRound(game, deck, hands, game.players.find(player => player.uid === game.declaringPlayerId), now);
    return [];
  }
  if (game.status !== 'IN_PROGRESS') return null;
  const current = game.players.find(player => player.uid === game.currentTurnPlayerId);
  const expired = active(game.players).filter(player =>
    now - timestamp(player.lastHeartbeat || game.startedAt || game.createdAt) >= LEASE_MS);
  const turnExpired = timestamp(game.turnDeadline) + TURN_GRACE_MS <= now;
  if (!expired.length && !turnExpired) return null;
  const changed = [];
  if (current && (expired.includes(current) || turnExpired)) {
    const hand = hands[current.uid];
    if (game.phase === 'DISCARD_PHASE' && removeExtraCard(game, hand, jokerFor(game, deck, current.uid))) {
      changed.push(current.uid);
    } else if (game.phase === 'DRAW_PHASE' && turnExpired) {
      const card = stockDraw(game, deck);
      if (card != null) game.openPile.push(card);
    }
    current.cardCount = hand.cards.length;
    if (turnExpired) {
      current.misses = (current.misses || 0) + 1;
      current.turnsPlayed = (current.turnsPlayed || 0) + 1;
      append(game, now, 'TURN_TIMEOUT', `${current.displayName} missed a turn.`, current.uid);
      if (current.misses >= 3 && !expired.includes(current)) {
        current.status = 'ELIMINATED';
        current.roundPenalty = game.maxPenalty;
      }
    }
  }
  for (const player of expired) {
    Object.assign(player, { status: 'ELIMINATED', roundPenalty: game.maxPenalty, connected: false, forfeited: true });
    append(game, now, 'PLAYER_ELIMINATED', `${player.displayName} disconnected.`, player.uid);
  }
  const survivors = active(game.players);
  if (survivors.length <= 1) settleRound(game, deck, hands, survivors[0], now);
  else if (current && (turnExpired || expired.includes(current))) advance(game, current, now);
  return changed;
}

function finishMatch(game, now, winner) {
  game.status = 'COMPLETED';
  game.winnerPlayerId = winner?.uid || null;
  game.endedAt = iso(now);
  game.turnDeadline = game.declarationDeadline = game.nextRoundStartTime = null;
  game.finalResults = game.players.map(entry => result(entry, entry.score, winner?.uid));
  append(game, now, 'GAME_COMPLETED', 'Match finished.');
}

// A player quits a running match. Unlike a host removal, this may hand the match to the last
// opponent: that player did not cause it.
function leaveGame(game, deck, hands, player, now) {
  const description = `${player.displayName} left the match.`;
  if (player.status !== 'ACTIVE' && game.status !== 'ROUND_OVER') {
    // Already dropped / wrong show / eliminated this round: keep that penalty, just never deal them in again.
    player.forfeited = true;
    append(game, now, 'PLAYER_ELIMINATED', description, player.uid);
    return { changed: [] };
  }
  if (game.status === 'IN_PROGRESS') {
    const { changed, isCurrent } = forfeitPlayer(game, deck, hands, player, now, description);
    const survivors = active(game.players);
    if (survivors.length <= 1 && game.entryType === 'COIN' && untouched(game, now)) {
      // Usually a lobby "leave" racing the host's start: nobody has played, so refund everyone.
      return { ...cancelMatch(game, now, player.uid, `${player.displayName} left before the first move, so the match was cancelled.`), changed };
    }
    if (survivors.length <= 1) settleRound(game, deck, hands, survivors[0], now);
    else if (isCurrent) advance(game, player, now);
    return { changed };
  }
  if (game.status === 'DECLARING') {
    if (player.uid === game.declaringPlayerId) {
      // The declaration stands; the leaver is simply not dealt into later rounds.
      player.forfeited = true;
      append(game, now, 'PLAYER_ELIMINATED', description, player.uid);
      return { changed: [] };
    }
    const submitted = game.submittedPlayerUids.includes(player.uid);
    if (!submitted) Object.assign(player, { status: 'ELIMINATED', roundPenalty: game.maxPenalty });
    player.forfeited = true;
    append(game, now, 'PLAYER_ELIMINATED', description, player.uid);
    if (active(game.players).every(entry => game.submittedPlayerUids.includes(entry.uid))) {
      settleRound(game, deck, hands, game.players.find(entry => entry.uid === game.declaringPlayerId), now);
    }
    return { changed: [] };
  }
  // ROUND_OVER: scores are settled; drop the leaver from the next deals.
  Object.assign(player, { status: 'ELIMINATED', forfeited: true });
  append(game, now, 'PLAYER_ELIMINATED', description, player.uid);
  const remaining = game.players.filter(entry => entry.status !== 'ELIMINATED');
  if (remaining.length < 2) finishMatch(game, now, remaining[0]);
  return { changed: [] };
}

function play(game, deck, hands, uid, action, input, now) {
  const player = game.players.find(entry => entry.uid === uid);
  requireState(player, 'You are not seated at this game.', 'permission-denied');
  const hand = hands[uid];
  if (action === 'heartbeat' || action === 'disconnect') {
    if (game.status === 'COMPLETED' || player.forfeited) return null;
    const connected = action === 'heartbeat';
    if (connected && player.connected && now - timestamp(player.lastHeartbeat) < 10_000) return null;
    if (!connected && !player.connected) return null;
    if (connected && now - timestamp(player.lastHeartbeat || game.startedAt || game.createdAt) >= LEASE_MS) {
      const changed = tick(game, deck, hands, now);
      if (changed != null) return { changed };
    }
    player.connected = connected;
    player.disconnectedAt = connected ? null : iso(now);
    if (connected) player.lastHeartbeat = iso(now);
    return { changed: [] };
  }
  if (action === 'tick' || action === 'nextRound') {
    if (action === 'nextRound' && input.expectedRound != null && input.expectedRound !== game.currentRound) {
      return null;
    }
    if (action === 'nextRound' && game.status === 'ROUND_OVER' && player.isHost) {
      return { changed: newDeal(game, hands, deck, now, false) };
    }
    const changed = tick(game, deck, hands, now);
    return changed == null ? null : { changed };
  }
  requireState(input.expectedRound == null || input.expectedRound === game.currentRound, 'Round changed.');
  requireState(input.expectedTurnNumber == null || input.expectedTurnNumber === game.turnNumber, 'Turn changed.');
  if (action === 'submitFinalHand') {
    requireState(game.status === 'DECLARING' && now < timestamp(game.declarationDeadline), 'The declaration window closed.');
    requireState(player.status === 'ACTIVE' && uid !== game.declaringPlayerId, 'This player is not eligible to submit.');
    const existing = game.finalResults.find(entry => entry.uid === uid);
    if (existing) return { changed: null, response: { score: existing.score } };
    const groups = groupedCards(input.groups, hand.cards);
    const score = scoreGroups(groups, jokerFor(game, deck, uid), game.maxPenalty);
    game.submittedPlayerUids.push(uid);
    game.finalResults.push(result(player, score, game.declaringPlayerId));
    append(game, now, 'FINAL_HAND_SUBMITTED', `${player.displayName} submitted with ${score} points.`, uid);
    if (active(game.players).every(entry => game.submittedPlayerUids.includes(entry.uid))) {
      settleRound(game, deck, hands, game.players.find(entry => entry.uid === game.declaringPlayerId), now);
    }
    return { changed: [], response: { score } };
  }
  if (action === 'endGameByHost' || action === 'removePlayerByHost') {
    requireState(player.isHost, 'Only the host can do this.', 'permission-denied');
    if (game.status === 'COMPLETED') return null;
    const coin = game.entryType === 'COIN';
    if (action === 'endGameByHost') {
      // A coin match can only be cancelled before anyone has played, so a losing host
      // cannot wipe out a winner's prize with refunds.
      requireState(!coin || untouched(game, now), 'A coin match can only be cancelled before the first move.');
      return cancelMatch(game, now, uid, 'The host cancelled the match.');
    }
    requireState(game.status === 'IN_PROGRESS', 'Players can be removed between actions in an active round.');
    requireState(!player.forfeited && player.status !== 'ELIMINATED', 'You are no longer in this match.');
    // In a coin match the host cannot remove anyone once play has started: idle or vanished
    // players are already handled by the turn timer, the 3-miss rule and the connection lease.
    requireState(!coin || untouched(game, now), 'Players cannot be removed from a coin match once play has started.');
    const target = game.players.find(entry => entry.uid === input.targetUid);
    requireState(target && target.uid !== uid, 'Select another seated player.', 'invalid-argument');
    if (target.forfeited) return null;
    const { changed, isCurrent } = forfeitPlayer(game, deck, hands, target, now, `${target.displayName} was removed by the host.`);
    const survivors = active(game.players);
    if (survivors.length <= 1 && coin) {
      // The host must not win the pot by removing the last opponent: cancel and refund everyone.
      const cancelled = cancelMatch(game, now, uid, 'The host removed the last opponent, so the match was cancelled.');
      return { ...cancelled, changed };
    }
    if (survivors.length <= 1) settleRound(game, deck, hands, survivors[0], now);
    else if (isCurrent) advance(game, target, now);
    return { changed };
  }
  if (action === 'leaveGame') {
    if (game.status === 'COMPLETED' || player.forfeited) return null;
    return leaveGame(game, deck, hands, player, now);
  }

  requireState(game.status === 'IN_PROGRESS' && player.status === 'ACTIVE', 'This round is not active.');
  if (action === 'openClosedJoker') {
    if (game.jokerMode !== 'CLOSED' || game.openedJokerPlayerUids.includes(uid)) return null;
    requireState(hand.cards.length === 13 && hasPureSequenceInHand(hand.cards.map(cardFromInt)), 'A pure sequence in a 13-card hand is required.');
    reveal(game, deck, hands, player, now);
    return { changed: [uid], response: { joker: deck.joker } };
  }
  requireState(game.currentTurnPlayerId === uid, 'It is not your turn.', 'permission-denied');
  requireState(!game.turnDeadline || now < timestamp(game.turnDeadline) + TURN_GRACE_MS, 'The turn expired.');
  if (action === 'drawFromClosed' || action === 'drawFromOpen') {
    requireState(game.phase === 'DRAW_PHASE' && hand.cards.length === 13, 'Draw requires a 13-card hand.');
    const fromOpen = action === 'drawFromOpen';
    const card = fromOpen ? game.openPile.pop() : stockDraw(game, deck);
    requireState(card != null, fromOpen ? 'Open pile is empty.' : 'No cards are available in the closed deck.');
    hand.cards.push(card);
    player.cardCount = 14;
    game.phase = 'DISCARD_PHASE';
    game.cardDrawnFromOpenThisTurn = fromOpen ? card : null;
    append(game, now, fromOpen ? 'DRAW_OPEN' : 'DRAW_CLOSED',
      `${player.displayName} drew from the ${fromOpen ? 'open pile' : 'closed deck'}.`, uid, fromOpen ? card : null);
    return { changed: [uid], response: { drawnCard: card } };
  }
  if (action === 'dropGame') {
    requireState(game.phase === 'DRAW_PHASE', 'Drop before drawing.');
    const penalty = (player.turnsPlayed || 0) === 0 ? game.firstDropPenalty : game.middleDropPenalty;
    player.status = 'DROPPED';
    player.roundPenalty = player.score = penalty;
    append(game, now, 'DROP', `${player.displayName} dropped (${penalty} points).`, uid);
    const survivors = active(game.players);
    if (survivors.length <= 1) settleRound(game, deck, hands, survivors[0], now);
    else advance(game, player, now);
    return { changed: [], response: { penalty } };
  }
  requireState(action === 'discardCard' || action === 'declareGame', 'Unknown game action.', 'invalid-argument');
  requireState(game.phase === 'DISCARD_PHASE' && hand.cards.length === 14, 'Draw before finishing this turn.');
  const card = cardId(input.card ?? input.cardIntVal ?? input.discardCardIntVal);
  requireState(hand.cards.includes(card), 'Card is not in your hand.', 'invalid-argument');
  const remaining = hand.cards.filter(id => id !== card);
  if (action === 'discardCard') {
    requireState(card !== game.cardDrawnFromOpenThisTurn, 'The card drawn from the open pile cannot be discarded on the same turn.');
    hand.cards = remaining;
    player.cardCount = 13;
    player.turnsPlayed = (player.turnsPlayed || 0) + 1;
    game.openPile.push(card);
    append(game, now, 'DISCARD', `${player.displayName} discarded.`, uid, card);
    advance(game, player, now);
    return { changed: [uid] };
  }
  const groups = groupedCards(input.groups, remaining);
  const life = hasPureSequenceInHand(groups.flat());
  const joker = life ? cardFromInt(deck.joker) : jokerFor(game, deck, uid);
  const diagnosis = validateDeclaration(groups, joker);
  const isValid = diagnosis.isValid || evaluatePartitions(groups.flat(), joker).canDeclare;
  hand.cards = remaining;
  player.cardCount = 13;
  if (!isValid) {
    game.openPile.push(card);
    player.status = 'WRONG_SHOW';
    player.failedDeclarations = (player.failedDeclarations || 0) + 1;
    player.roundPenalty = player.score = game.maxPenalty;
    append(game, now, 'DECLARE_INVALID', `${player.displayName} made an invalid declaration.`, uid, card);
    const survivors = active(game.players);
    if (survivors.length <= 1) settleRound(game, deck, hands, survivors[0], now);
    else advance(game, player, now);
    return { changed: [uid], response: { isValid, message: diagnosis.errorMessage } };
  }
  if (game.jokerMode === 'CLOSED' && !game.openedJokerPlayerUids.includes(uid)) {
    reveal(game, deck, hands, player, now);
  }
  Object.assign(game, {
    status: 'DECLARING', declaringPlayerId: uid, declaringPlayerName: player.displayName,
    finishCard: card, declarationDeadline: iso(now + 30000), turnDeadline: null,
    submittedPlayerUids: [uid], finalResults: [result(player, 0, uid)],
  });
  append(game, now, 'DECLARE_VALID', `${player.displayName} declared. Opponents have 30 seconds to submit.`, uid, card);
  if (active(game.players).length === 1) settleRound(game, deck, hands, player, now);
  return { changed: [uid], response: { isValid, message: 'Valid declaration.' } };
}

module.exports = { GameError, requireState, newDeal, wakeAt, cardId, tick, play };
