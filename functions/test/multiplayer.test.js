const assert = require('node:assert/strict');
const { test } = require('node:test');
const { newDeal, play, tick, wakeAt } = require('../engine/multiplayer');
const { calculateLoserScore, cardFromInt } = require('../engine/rummyRules');
const { rewardFor } = require('../economy');

const now = Date.parse('2026-11-25T08:00:00Z');
const winningGroups = [[1, 2, 3], [14, 15, 16], [8, 21, 34, 47], [23, 36, 49]];

function match(count, config = {}) {
  const game = {
    gameMode: 'Points Rummy', jokerMode: 'CLOSED', maxPenalty: 80, firstDropPenalty: 20,
    middleDropPenalty: 40, turnTimerSeconds: 30, ...config,
    players: Array.from({ length: count }, (_, seatIndex) => ({
      uid: `p${seatIndex}`, seatIndex, displayName: `Player ${seatIndex}`, isHost: seatIndex === 0,
      connected: true, score: 0,
    })),
  };
  const hands = {};
  const deck = {};
  newDeal(game, hands, deck, now, true);
  return { game, hands, deck };
}

function physicalCards(game, deck, hands) {
  return [...Object.values(hands).flatMap(hand => hand.cards), ...game.openPile,
    ...deck.hiddenCards, deck.joker, ...(game.finishCard == null ? [] : [game.finishCard])];
}

test('a deal and two turn paths conserve every physical card for 2–6 players', () => {
  for (let count = 2; count <= 6; count++) {
    const { game, deck, hands } = match(count);
    const initial = physicalCards(game, deck, hands).sort((a, b) => a - b);
    assert.equal(new Set(initial).size, count === 2 ? 54 : 108);
    const first = play(game, deck, hands, 'p0', 'drawFromClosed', {}, now).response.drawnCard;
    assert.equal(hands.p0.cards.length, 14);
    play(game, deck, hands, 'p0', 'discardCard', { card: first }, now);
    assert.equal(game.currentTurnPlayerId, 'p1');
    play(game, deck, hands, 'p1', 'drawFromOpen', {}, now);
    assert.throws(() => play(game, deck, hands, 'p1', 'discardCard', { card: first }, now), /open pile/);
    play(game, deck, hands, 'p1', 'discardCard', { card: hands.p1.cards[0] }, now);
    assert.deepEqual(physicalCards(game, deck, hands).sort((a, b) => a - b), initial);
  }
});

test('closed stock recycles the lower pile and leaves the top card', () => {
  const { game, deck, hands } = match(2);
  const top = game.openPile.at(-1);
  game.openPile.unshift(...deck.hiddenCards.splice(0));
  const before = physicalCards(game, deck, hands).sort((a, b) => a - b);
  play(game, deck, hands, 'p0', 'drawFromClosed', {}, now);
  assert.deepEqual(game.openPile, [top]);
  assert.equal(hands.p0.cards.length, 14);
  assert.deepEqual(physicalCards(game, deck, hands).sort((a, b) => a - b), before);
});

test('timeout discards a legal card even when the timed-out player is absent', () => {
  const { game, deck, hands } = match(2);
  const open = play(game, deck, hands, 'p0', 'drawFromOpen', {}, now).response.drawnCard;
  const expiry = Date.parse(game.turnDeadline) + 4000;
  assert.equal(tick(game, deck, hands, expiry - 1), null);
  assert.deepEqual(tick(game, deck, hands, expiry), ['p0']);
  assert.equal(hands.p0.cards.length, 13);
  assert.ok(hands.p0.cards.includes(open));
  assert.equal(game.currentTurnPlayerId, 'p1');
  assert.equal(game.players[0].misses, 1);
  assert.equal(tick(game, deck, hands, expiry), null);
});

test('a no-limit table still caps an idle, connected turn at 120 s (S3)', () => {
  const { game, deck, hands } = match(2, { turnTimerSeconds: 0 });
  assert.equal(game.turnTimerSeconds, 0);
  assert.equal(game.turnDeadline, new Date(now + 120000).toISOString());
  play(game, deck, hands, 'p0', 'heartbeat', {}, now + 100000);
  play(game, deck, hands, 'p1', 'heartbeat', {}, now + 100000);
  assert.equal(tick(game, deck, hands, now + 120000), null);
  tick(game, deck, hands, now + 124000);
  assert.equal(game.status, 'IN_PROGRESS');
  assert.equal(game.currentTurnPlayerId, 'p1');
  assert.equal(game.players[0].misses, 1);
  assert.equal(hands.p0.cards.length, 13);
});

test('an abrupt disconnect still expires at a no-limit table', () => {
  const { game, deck, hands } = match(2, { turnTimerSeconds: 0 });
  // p0 vanishes during p1's turn; p1 keeps playing inside the hidden cap.
  play(game, deck, hands, 'p0', 'drawFromClosed', {}, now);
  play(game, deck, hands, 'p0', 'discardCard', { card: hands.p0.cards[0] }, now);
  const expiry = now + 180000;
  play(game, deck, hands, 'p1', 'heartbeat', {}, expiry - 1000);
  game.turnDeadline = new Date(expiry + 60000).toISOString();
  assert.equal(wakeAt(game), new Date(expiry).toISOString());
  tick(game, deck, hands, expiry);
  assert.equal(game.status, 'COMPLETED');
  assert.equal(game.winnerPlayerId, 'p1');
  assert.equal(game.players[0].status, 'ELIMINATED');
});

test('final scoring uses committed hands and the configured cap across declarations', () => {
  const { game, deck, hands } = match(3, { maxPenalty: 60, gameMode: 'Best of 2 Deals' });
  deck.joker = 51;
  const finish = 45;
  hands.p0.cards = [...winningGroups.flat(), finish];
  game.phase = 'DISCARD_PHASE';
  assert.throws(() => play(game, deck, hands, 'p0', 'declareGame',
    { card: finish, groups: [[1, 1, 3], ...winningGroups.slice(1)] }, now), /exactly/);
  const show = play(game, deck, hands, 'p0', 'declareGame', { card: finish, groups: winningGroups }, now);
  assert.equal(show.response.isValid, true);
  assert.equal(game.openJoker, null);
  assert.equal(hands.p0.revealedJoker, deck.joker);
  const expiry = Date.parse(game.declarationDeadline);
  assert.throws(() => play(game, deck, hands, 'p1', 'submitFinalHand', { groups: [hands.p1.cards] }, expiry), /closed/);
  tick(game, deck, hands, expiry);
  assert.equal(game.status, 'ROUND_OVER');
  assert.equal(game.finalResults.length, 3);
  assert.ok(game.finalResults.every(entry => entry.score <= 60));
  assert.equal(calculateLoserScore(winningGroups.flat(), cardFromInt(deck.joker)), 0);
  tick(game, deck, hands, Date.parse(game.nextRoundStartTime));
  assert.equal(game.currentRound, 2);
  assert.throws(() => play(game, deck, hands, game.currentTurnPlayerId, 'drawFromClosed',
    { expectedRound: 1, expectedTurnNumber: 0 }, expiry + 7000), /Round changed/);
  assert.equal(game.finishCard, null);
});

test('daily reward parses old date formats and rolls from day seven to day one', () => {
  assert.throws(() => rewardFor({ lastRewardDate: '2026-11-25T00:00:00Z' }, now), /already claimed/);
  assert.equal(rewardFor({ lastRewardDate: '2026-11-24', loginStreak: 7 }, now).streak, 1);
  assert.equal(rewardFor({ lastRewardDate: '2026-11-24T00:00:00Z', loginStreak: 1 }, now).streak, 2);
});

test('settlement scoring matches the Dart engine on long or crowded melds', () => {
  assert.equal(calculateLoserScore([80, 13, 57, 39, 24, 25, 29, 61, 62, 99, 90, 50, 96], cardFromInt(67)), 27);
  assert.equal(calculateLoserScore([0, 3, 11, 19, 15, 52, 9, 41, 31, 30, 32, 17, 26], cardFromInt(39)), 4);
});

test('a wrong show applies the configured penalty and advances to the next eligible seat', () => {
  const { game, deck, hands } = match(3, { maxPenalty: 65 });
  const cards = [0, 2, 4, 6, 13, 15, 17, 26, 28, 30, 39, 41, 43];
  const finish = 45;
  deck.joker = 51;
  hands.p0.cards = [...cards, finish];
  game.phase = 'DISCARD_PHASE';
  const show = play(game, deck, hands, 'p0', 'declareGame', {
    card: finish, groups: cards.map(card => [card]),
  }, now);
  assert.equal(show.response.isValid, false);
  assert.equal(game.status, 'IN_PROGRESS');
  assert.equal(game.currentTurnPlayerId, 'p1');
  assert.equal(game.players[0].status, 'WRONG_SHOW');
  assert.equal(game.players[0].score, 65);
  assert.equal(hands.p0.cards.length, 13);
});

test('Pool 101 and Pool 201 preserve cumulative scores across every redeal', () => {
  for (const limit of [101, 201]) {
    const { game, deck, hands } = match(2, { gameMode: `Pool ${limit}`, turnTimerSeconds: 0 });
    let at = now;
    for (let round = 1; round <= Math.ceil(limit / 20); round++) {
      if (game.currentTurnPlayerId === 'p1') {
        const card = play(game, deck, hands, 'p1', 'drawFromClosed', {}, at).response.drawnCard;
        play(game, deck, hands, 'p1', 'discardCard', { card }, at);
      }
      play(game, deck, hands, 'p0', 'dropGame', {}, at);
      assert.equal(game.roundHistory.length, round);
      assert.equal(game.roundHistory.at(-1).results.find(player => player.uid === 'p0').cumulativeScore, round * 20);
      if (round * 20 < limit) {
        assert.equal(game.status, 'ROUND_OVER');
        at = Date.parse(game.nextRoundStartTime);
        tick(game, deck, hands, at);
        assert.equal(game.currentRound, round + 1);
        assert.ok(Object.values(hands).every(hand => hand.cards.length === 13));
      } else {
        assert.equal(game.status, 'COMPLETED');
        assert.equal(game.winnerPlayerId, 'p1');
      }
    }
  }
});

test('the Closed Joker stays private until a pure sequence is held at thirteen cards', () => {
  const { game, deck, hands } = match(3);
  hands.p0.cards = Array.from({ length: 14 }, (_, index) => index);
  assert.throws(() => play(game, deck, hands, 'p0', 'openClosedJoker', {}, now), /13-card/);
  assert.equal(game.openedJokerPlayerUids.length, 0);
  hands.p0.cards.pop();
  const reveal = play(game, deck, hands, 'p0', 'openClosedJoker', {}, now);
  assert.deepEqual(reveal.changed, ['p0']);
  assert.equal(hands.p0.revealedJoker, deck.joker);
  assert.equal(hands.p1.revealedJoker, undefined);
  assert.equal(game.openJoker, null);
});

test('host removing the last opponent in a coin match cancels it instead of paying the host (S1)', () => {
  const startedAt = new Date(now).toISOString();
  const { game, deck, hands } = match(2, { entryType: 'COIN', prizePool: 200, startedAt });
  const out = play(game, deck, hands, 'p0', 'removePlayerByHost', { targetUid: 'p1' }, now + 2000);
  assert.equal(out.cancelled, true);
  assert.equal(game.status, 'COMPLETED');
  assert.equal(game.winnerPlayerId, null);
  // A free table keeps the old behaviour: the host simply wins.
  const free = match(2, { entryType: 'FREE' });
  const freeOut = play(free.game, free.deck, free.hands, 'p0', 'removePlayerByHost', { targetUid: 'p1' }, now);
  assert.notEqual(freeOut.cancelled, true);
  assert.equal(free.game.winnerPlayerId, 'p0');
});

test('once coin play has started the host cannot remove anyone (critic H1)', () => {
  const startedAt = new Date(now).toISOString();
  const late = match(2, { entryType: 'COIN', startedAt });
  play(late.game, late.deck, late.hands, 'p0', 'drawFromClosed', {}, now);
  play(late.game, late.deck, late.hands, 'p0', 'discardCard', { card: late.hands.p0.cards[0] }, now);
  assert.throws(() => play(late.game, late.deck, late.hands, 'p0', 'removePlayerByHost', { targetUid: 'p1' }, now + 60000),
    /once play has started/);
  assert.equal(late.game.status, 'IN_PROGRESS');
  // Waiting past the start window without moving does not reopen it either.
  const idle = match(3, { entryType: 'COIN', startedAt });
  assert.throws(() => play(idle.game, idle.deck, idle.hands, 'p0', 'removePlayerByHost', { targetUid: 'p1' }, now + 30000),
    /once play has started/);
});

test('a coin match can only be cancelled in the first seconds, before any draw (S2, critic M1)', () => {
  const startedAt = new Date(now).toISOString();
  const fresh = match(3, { entryType: 'COIN', startedAt });
  assert.equal(play(fresh.game, fresh.deck, fresh.hands, 'p0', 'endGameByHost', {}, now + 3000).cancelled, true);
  const drawn = match(3, { entryType: 'COIN', startedAt });
  play(drawn.game, drawn.deck, drawn.hands, 'p0', 'drawFromClosed', {}, now);
  assert.throws(() => play(drawn.game, drawn.deck, drawn.hands, 'p0', 'endGameByHost', {}, now + 1000), /before the first move/);
  const slow = match(3, { entryType: 'COIN', startedAt });
  assert.throws(() => play(slow.game, slow.deck, slow.hands, 'p0', 'endGameByHost', {}, now + 11000), /before the first move/);
  // A leave after the window in a 2-player coin match hands the match to the opponent (no free redeal).
  const mull = match(2, { entryType: 'COIN', startedAt });
  const left = play(mull.game, mull.deck, mull.hands, 'p1', 'leaveGame', {}, now + 15000);
  assert.notEqual(left.cancelled, true);
  assert.equal(mull.game.winnerPlayerId, 'p0');
  // ...but inside the window (a lobby leave racing the start) everyone is refunded.
  const race = match(2, { entryType: 'COIN', startedAt });
  assert.equal(play(race.game, race.deck, race.hands, 'p1', 'leaveGame', {}, now + 1000).cancelled, true);
  // Free tables can still be ended at any time.
  const free = match(3, { entryType: 'FREE' });
  play(free.game, free.deck, free.hands, 'p0', 'drawFromClosed', {}, now);
  assert.equal(play(free.game, free.deck, free.hands, 'p0', 'endGameByHost', {}, now).cancelled, true);
});

test('leaveGame forfeits mid-turn, returns the extra card and never deals the leaver in again (S4)', () => {
  const { game, deck, hands } = match(3, { gameMode: 'Pool 101' });
  const before = physicalCards(game, deck, hands).sort((a, b) => a - b);
  play(game, deck, hands, 'p0', 'drawFromClosed', {}, now);
  const out = play(game, deck, hands, 'p0', 'leaveGame', {}, now);
  assert.deepEqual(out.changed, ['p0']);
  assert.equal(hands.p0.cards.length, 13);
  assert.equal(game.players[0].forfeited, true);
  assert.equal(game.currentTurnPlayerId, 'p1');
  assert.deepEqual(physicalCards(game, deck, hands).sort((a, b) => a - b), before);
  assert.equal(play(game, deck, hands, 'p0', 'leaveGame', {}, now), null);
  // A second leaver leaves one player: the match ends and they win it.
  play(game, deck, hands, 'p1', 'leaveGame', {}, now);
  assert.equal(game.status, 'COMPLETED');
  assert.equal(game.winnerPlayerId, 'p2');
  assert.ok(game.players.filter(p => p.uid !== 'p2').every(p => p.status === 'ELIMINATED'));
});

test('a leaver at ROUND_OVER ends a two-player series for the opponent (S4)', () => {
  const { game, deck, hands } = match(2, { gameMode: 'Best of 2 Deals' });
  play(game, deck, hands, 'p0', 'dropGame', {}, now);
  assert.equal(game.status, 'ROUND_OVER');
  play(game, deck, hands, 'p0', 'leaveGame', {}, now);
  assert.equal(game.status, 'COMPLETED');
  assert.equal(game.winnerPlayerId, 'p1');
});

test('a leaver who dropped keeps the drop penalty, not the full penalty (S4)', () => {
  const { game, deck, hands } = match(3, { gameMode: 'Points Rummy' });
  play(game, deck, hands, 'p0', 'dropGame', {}, now);
  const penalty = game.players[0].roundPenalty;
  play(game, deck, hands, 'p0', 'leaveGame', {}, now);
  assert.equal(game.players[0].roundPenalty, penalty);
  assert.equal(game.players[0].forfeited, true);
});
