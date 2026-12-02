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

test('an abrupt disconnect still expires at a no-limit table', () => {
  const { game, deck, hands } = match(2, { turnTimerSeconds: 0 });
  assert.equal(game.turnDeadline, null);
  const expiry = now + 180000;
  play(game, deck, hands, 'p1', 'heartbeat', {}, expiry - 1000);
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
