// Multiplayer game-matrix simulation against the authoritative server engine.
//
// Plays full matches for every combination of player count (2–6), game mode,
// joker mode and turn timer with heuristic players, injecting drops, invalid
// declarations, turn timeouts, disconnects, late/missing submissions and host
// actions. After every engine call it checks card conservation and game-state
// invariants. Run: node test/game_matrix.sim.js [gamesPerConfig] [seed-report.json]
const { performance } = require('node:perf_hooks');
const fs = require('node:fs');
const { newDeal, play, tick } = require('../engine/multiplayer');
const R = require('../engine/rummyRules');

const GAMES_PER_CONFIG = Number(process.argv[2] || 6);
const REPORT_PATH = process.argv[3] || null;
const MODES = ['Points Rummy', 'Pool 101', 'Pool 201', 'Best of 2 Deals'];
const JOKERS = ['OPEN', 'CLOSED'];
const TIMERS = [0, 30];
const MAX_TURNS_PER_ROUND = 500;
const MAX_ROUNDS = 40;

// Small deterministic PRNG so failures can be replayed by seed.
function rng(seed) {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x6D2B79F5) >>> 0;
    let t = s;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const failures = [];
const stats = {
  games: 0, rounds: 0, turns: 0, actions: 0, validDeclares: 0, invalidDeclares: 0, drops: 0,
  firstDrops: 0, middleDrops: 0, timeouts: 0, threeMissEliminations: 0, disconnectEliminations: 0,
  reshuffles: 0, openDraws: 0, closedDraws: 0, submissions: 0, missedSubmissions: 0,
  closedJokerOpens: 0, hostEnds: 0, hostRemovals: 0, leavers: 0, rejectedIllegal: 0, completed: 0,
  poolEliminations: 0, maxRoundsInMatch: 0, stalledRounds: 0,
};
const perConfig = {};

function fail(ctx, message, extra = {}) {
  failures.push({ config: ctx.config, seed: ctx.seed, round: ctx.game?.currentRound, turn: ctx.game?.turnNumber,
    message, ...extra });
  throw new Error(`INVARIANT: ${message}`);
}

const joker = (ctx, uid) => {
  const { game, deck } = ctx;
  return game.jokerMode !== 'CLOSED' || game.openedJokerPlayerUids.includes(uid) ? R.cardFromInt(deck.joker) : null;
};

// ---------- invariants ----------
function physicalCards(game, deck, hands) {
  return [...Object.values(hands).flatMap(h => h.cards), ...game.openPile, ...deck.hiddenCards, deck.joker,
    ...(game.finishCard == null ? [] : [game.finishCard])];
}

function checkInvariants(ctx, label) {
  const { game, deck, hands } = ctx;
  const seated = game.players.filter(p => p.status !== 'ELIMINATED' || game.status !== 'IN_PROGRESS');
  if (['IN_PROGRESS', 'DECLARING'].includes(game.status)) {
    const cards = physicalCards(game, deck, hands);
    const unique = new Set(cards);
    if (unique.size !== cards.length) fail(ctx, `${label}: duplicate physical card`, { dupes: cards.length - unique.size });
    if (cards.length !== ctx.shoeSize) fail(ctx, `${label}: card count ${cards.length} != shoe ${ctx.shoeSize}`);
    if (cards.some(c => !Number.isInteger(c) || c < 0 || c >= 108)) fail(ctx, `${label}: invalid card id`);
    if (game.closedDeckRemaining !== deck.hiddenCards.length) fail(ctx, `${label}: closedDeckRemaining out of sync`);
  }
  if (game.status === 'IN_PROGRESS') {
    const current = game.players.find(p => p.uid === game.currentTurnPlayerId);
    if (!current || current.status !== 'ACTIVE') fail(ctx, `${label}: current turn player not ACTIVE (${current?.status})`);
    for (const p of game.players) {
      const n = hands[p.uid]?.cards.length ?? 0;
      if (p.cardCount !== n) fail(ctx, `${label}: cardCount ${p.cardCount} != hand ${n} for ${p.uid}`);
      if (p.status === 'ACTIVE') {
        const expected = p.uid === current.uid && game.phase === 'DISCARD_PHASE' ? 14 : 13;
        if (n !== expected) fail(ctx, `${label}: ${p.uid} holds ${n}, expected ${expected} (${game.phase})`);
      }
    }
    if (game.openPile.length < 1 && deck.hiddenCards.length === 0) fail(ctx, `${label}: no cards left to draw`);
  }
  for (const p of game.players) {
    if (!Number.isFinite(p.score) || p.score < 0) fail(ctx, `${label}: bad score ${p.score} for ${p.uid}`);
  }
  void seated;
}

function checkSettlement(ctx, before) {
  const { game } = ctx;
  const last = game.roundHistory.at(-1);
  if (!last || last.round !== before.round) fail(ctx, 'settle: round history not appended');
  const limit = game.gameMode === 'Pool 101' ? 101 : game.gameMode === 'Pool 201' ? 201 : Infinity;
  const pool = Number.isFinite(limit);
  const deals = game.gameMode === 'Best of 2 Deals';
  for (const r of last.results) {
    const p = game.players.find(x => x.uid === r.uid);
    const prevCum = (game.roundHistory.at(-2)?.results || []).find(x => x.uid === r.uid)?.cumulativeScore || 0;
    if (r.cumulativeScore !== prevCum + r.roundScore) fail(ctx, 'settle: cumulative != previous + round', { r });
    const status = before.status[r.uid];
    if (last.winnerUid === r.uid && r.roundScore !== 0) fail(ctx, 'settle: round winner scored non-zero', { r });
    if (status === 'DROPPED' && r.roundScore !== before.penalty[r.uid]) fail(ctx, 'settle: dropped score != drop penalty', { r, penalty: before.penalty[r.uid] });
    if (status === 'WRONG_SHOW' && r.roundScore !== game.maxPenalty) fail(ctx, 'settle: wrong show != max penalty', { r });
    if (status === 'ACTIVE' && last.winnerUid !== r.uid && r.roundScore > game.maxPenalty) fail(ctx, 'settle: loser above cap', { r });
    if (r.isEliminated !== (p.forfeited === true || r.cumulativeScore >= limit)) fail(ctx, 'settle: elimination flag wrong', { r });
    if ((pool || deals) && p.score !== r.cumulativeScore) fail(ctx, 'settle: player.score != cumulative', { r, score: p.score });
    if (!pool && !deals && p.score !== r.roundScore) fail(ctx, 'settle: points score != round score', { r, score: p.score });
  }
  const remaining = game.players.filter(p => p.status !== 'ELIMINATED');
  const shouldComplete = (!pool && !deals) || remaining.length < 2 || (deals && game.currentRound >= 2);
  if (shouldComplete !== (game.status === 'COMPLETED')) fail(ctx, `settle: completion wrong (status ${game.status})`);
  if (game.status === 'COMPLETED') {
    if (!game.winnerPlayerId && remaining.length > 0) fail(ctx, 'settle: completed without winner');
    if (pool || deals) {
      const best = Math.min(...remaining.map(p => p.score));
      const w = game.players.find(p => p.uid === game.winnerPlayerId);
      if (w && w.score !== best) fail(ctx, 'settle: match winner is not lowest score among remaining', { winnerScore: w.score, best });
      if (w && w.status === 'ELIMINATED') fail(ctx, 'settle: match winner is eliminated');
    }
    const flagged = game.finalResults.filter(r => r.isWinner);
    if (game.winnerPlayerId && flagged.length !== 1) fail(ctx, 'settle: finalResults winner flags != 1');
  }
}

// ---------- heuristic player ----------
function melds(cards, jk) {
  // All valid 3+ card melds (by index mask) among up to 14 cards.
  const out = [];
  const n = cards.length;
  for (let mask = 1; mask < (1 << n); mask++) {
    const bits = popcount(mask);
    if (bits < 3 || bits > 13) continue;
    const group = cards.filter((_, i) => mask & (1 << i));
    let type = -1;
    if (R.validatePureSequence(group, jk).isValid) type = 2;
    else if (R.validateImpureSequence(group, jk).isValid) type = 1;
    else if (R.validateSet(group, jk).isValid) type = 0;
    if (type >= 0) out.push({ mask, type });
  }
  return out;
}
function popcount(x) { let c = 0; while (x) { x &= x - 1; c++; } return c; }

// Exact declaration finder: full cover, >=1 pure, >=2 sequences.
function findDeclaration(ids, jk) {
  const cards = ids.map(R.cardFromInt);
  const all = melds(cards, jk);
  const full = (1 << cards.length) - 1;
  const memo = new Map();
  function dfs(used, pure, seqs) {
    if (used === full) return pure && seqs >= 2 ? [] : null;
    const key = used * 8 + (pure ? 4 : 0) + Math.min(seqs, 2);
    if (memo.has(key)) return memo.get(key);
    let first = 0;
    while (used & (1 << first)) first++;
    let res = null;
    for (const m of all) {
      if (!(m.mask & (1 << first)) || (m.mask & used)) continue;
      const rest = dfs(used | m.mask, pure || m.type === 2, seqs + (m.type > 0 ? 1 : 0));
      if (rest) { res = [m.mask, ...rest]; break; }
    }
    memo.set(key, res);
    return res;
  }
  const masks = dfs(0, false, 0);
  return masks && masks.map(mask => ids.filter((_, i) => mask & (1 << i)));
}

// Greedy grouping for losers: disjoint highest-value melds, rest as one group.
function greedyGroups(ids, jk) {
  const cards = ids.map(R.cardFromInt);
  const value = mask => cards.reduce((s, c, i) => s + (mask & (1 << i) ? R.getCardDeadwoodValue(c, jk) : 0), 0);
  const all = melds(cards, jk).sort((a, b) => (b.type === 2) - (a.type === 2) || value(b.mask) - value(a.mask));
  let used = 0;
  const groups = [];
  for (const m of all) {
    if (m.mask & used) continue;
    used |= m.mask;
    groups.push(ids.filter((_, i) => m.mask & (1 << i)));
  }
  const rest = ids.filter((_, i) => !(used & (1 << i)));
  if (rest.length) groups.push(rest);
  return groups;
}

// Cheap "usefulness" score for a card within a hand (higher = keep).
function keepScore(card, hand, jk) {
  if (R.isJoker(card, jk)) return 1000;
  let s = 0;
  for (const o of hand) {
    if (o === card || o.isPrintedJoker) continue;
    if (o.rank === card.rank) s += 3;
    if (o.suit === card.suit) {
      const d = Math.abs(rankIdx(o.rank) - rankIdx(card.rank));
      if (d === 1) s += 4; else if (d === 2) s += 2;
    }
  }
  return s * 10 - R.getCardDeadwoodValue(card, jk);
}
const rankIdx = r => R.RANKS.indexOf(r);

function chooseDiscard(ctx, uid) {
  const { game, hands } = ctx;
  const jk = joker(ctx, uid);
  const ids = hands[uid].cards;
  const cards = ids.map(R.cardFromInt);
  let best = null;
  for (let i = 0; i < ids.length; i++) {
    if (ids[i] === game.cardDrawnFromOpenThisTurn) continue;
    const sc = keepScore(cards[i], cards, jk);
    if (!best || sc < best.sc) best = { id: ids[i], sc };
  }
  return best.id;
}

function tryDeclare(ctx, uid) {
  const { game, deck, hands } = ctx;
  const ids = hands[uid].cards;
  // Only search near-complete hands (cheap filter: most cards connected).
  const jk0 = joker(ctx, uid);
  const cards = ids.map(R.cardFromInt);
  const loose = cards.filter(c => keepScore(c, cards, jk0) < 20).length;
  if (loose > 2) return null;
  for (const discard of ids) {
    const rest = ids.filter(x => x !== discard);
    const restCards = rest.map(R.cardFromInt);
    const jk = R.hasPureSequenceInHand(restCards) ? R.cardFromInt(deck.joker) : joker(ctx, uid);
    const groups = findDeclaration(rest, jk);
    if (groups) return { discard, groups };
  }
  void game;
  return null;
}

// ---------- engine wrappers ----------
function act(ctx, uid, action, input = {}) {
  stats.actions++;
  const before = snapshotForSettle(ctx);
  const roundBefore = ctx.game.currentRound;
  const statusBefore = ctx.game.status;
  let out;
  try {
    out = play(ctx.game, ctx.deck, ctx.hands, uid, action, input, ctx.now);
  } catch (e) {
    const who = ctx.game.players.find(p => p.uid === uid);
    e.message += ` [${action}(${uid}) game=${ctx.game.status}/${ctx.game.phase} player=${who?.status} misses=${who?.misses}]`;
    throw e;
  }
  if (globalThis.SIM_TRACE && action !== 'heartbeat') {
    console.log(`R${roundBefore} ${statusBefore}->${ctx.game.status} ${action}(${uid})`,
      ctx.game.players.map(p => `${p.uid}:${p.status}:${p.score}`).join(' '));
  }
  afterEngine(ctx, before, roundBefore, statusBefore, `${action}(${uid})`);
  return out;
}

function runTick(ctx) {
  const before = snapshotForSettle(ctx);
  const roundBefore = ctx.game.currentRound;
  const statusBefore = ctx.game.status;
  const out = tick(ctx.game, ctx.deck, ctx.hands, ctx.now);
  if (globalThis.SIM_TRACE) console.log(`R${roundBefore} ${statusBefore}->${ctx.game.status} tick`);
  afterEngine(ctx, before, roundBefore, statusBefore, 'tick');
  return out;
}

function snapshotForSettle(ctx) {
  const { game } = ctx;
  return {
    round: game.currentRound,
    status: Object.fromEntries(game.players.map(p => [p.uid, p.status])),
    penalty: Object.fromEntries(game.players.map(p => [p.uid, p.roundPenalty])),
    hidden: ctx.deck.hiddenCards?.length,
  };
}

function afterEngine(ctx, before, roundBefore, statusBefore, label) {
  const { game } = ctx;
  const cancelled = label.startsWith('endGameByHost');
  if (!cancelled && ['IN_PROGRESS', 'DECLARING'].includes(statusBefore) && ['ROUND_OVER', 'COMPLETED'].includes(game.status)) {
    checkSettlement(ctx, before);
    stats.rounds++;
  }
  if (game.currentRound !== roundBefore) {
    ctx.shoeSize = game.players.filter(p => p.status === 'ACTIVE').length <= 2 ? 54 : 108;
    ctx.turnsThisRound = 0;
    for (const p of game.players) {
      if (p.status === 'ELIMINATED' && (ctx.hands[p.uid]?.cards.length || 0) !== 0) fail(ctx, 'eliminated player was dealt cards');
    }
  }
  if (before.hidden === 0 && ctx.deck.hiddenCards?.length > 0 && game.currentRound === roundBefore) stats.reshuffles++;
  checkInvariants(ctx, label);
}

function expectReject(ctx, uid, action, input, why) {
  const snapshot = JSON.stringify([ctx.game, ctx.deck, ctx.hands]);
  try {
    play(ctx.game, ctx.deck, ctx.hands, uid, action, input, ctx.now);
  } catch (e) {
    if (JSON.stringify([ctx.game, ctx.deck, ctx.hands]) !== snapshot) fail(ctx, `rejected ${action} (${why}) mutated state`);
    stats.rejectedIllegal++;
    return;
  }
  fail(ctx, `illegal ${action} accepted: ${why}`);
}

// ---------- match driver ----------
function playMatch(config, seed) {
  const rand = rng(seed);
  const origRandom = Math.random;
  Math.random = rand; // createShuffledDeck uses Math.random: make deals reproducible.
  const ctx = { config, seed, now: Date.parse('2026-12-10T10:00:00Z'), turnsThisRound: 0 };
  try {
    const game = {
      gameMode: config.mode, jokerMode: config.joker, maxPenalty: 80, firstDropPenalty: 20,
      middleDropPenalty: 40, turnTimerSeconds: config.timer, roundHistory: [], actionLog: [],
      startedAt: new Date(ctx.now).toISOString(),
      players: Array.from({ length: config.players }, (_, i) => ({
        uid: `p${i}`, seatIndex: i, displayName: `Player ${i}`, isHost: i === 0, connected: true, score: 0,
      })),
    };
    ctx.game = game; ctx.hands = {}; ctx.deck = {};
    newDeal(game, ctx.hands, ctx.deck, ctx.now, true);
    ctx.shoeSize = config.players <= 2 ? 54 : 108;
    checkInvariants(ctx, 'deal');
    // Scenario flags for this match
    const disconnector = rand() < 0.08 ? `p${1 + Math.floor(rand() * (config.players - 1))}` : null;
    const hostEndAtTurn = rand() < 0.03 ? 5 + Math.floor(rand() * 20) : -1;
    const hostRemoveAtTurn = config.players >= 3 && rand() < 0.05 ? 3 + Math.floor(rand() * 10) : -1;
    const leaveAtTurn = rand() < 0.08 ? 2 + Math.floor(rand() * 15) : -1;
    let totalTurns = 0;

    while (game.status !== 'COMPLETED') {
      if (game.currentRound > MAX_ROUNDS) fail(ctx, `match exceeded ${MAX_ROUNDS} rounds`);
      ctx.now += 2000 + Math.floor(rand() * 3000);
      // Heartbeats keep everyone but the disconnector alive.
      if (totalTurns % 5 === 0) {
        for (const p of game.players) {
          if (p.uid !== disconnector && !p.forfeited && game.status !== 'COMPLETED') act(ctx, p.uid, 'heartbeat');
        }
      }
      if (game.status === 'COMPLETED') break;
      if (game.status === 'ROUND_OVER') {
        if (rand() < 0.5) act(ctx, 'p0', 'nextRound', { expectedRound: game.currentRound });
        else { ctx.now += 7000; runTick(ctx); }
        continue;
      }
      if (game.status === 'DECLARING') {
        for (const p of game.players) {
          if (p.status !== 'ACTIVE' || game.submittedPlayerUids.includes(p.uid) || game.status !== 'DECLARING') continue;
          if (rand() < 0.15) { stats.missedSubmissions++; continue; }
          const groups = greedyGroups(ctx.hands[p.uid].cards, joker(ctx, p.uid));
          const r = act(ctx, p.uid, 'submitFinalHand', { groups });
          const score = r.response.score;
          if (score < 0 || score > game.maxPenalty) fail(ctx, `submitted score ${score} out of range`);
          stats.submissions++;
        }
        if (game.status === 'DECLARING') { ctx.now += 31000; runTick(ctx); }
        continue;
      }
      // IN_PROGRESS
      totalTurns++; stats.turns++; ctx.turnsThisRound++;
      if (ctx.turnsThisRound > MAX_TURNS_PER_ROUND) { stats.stalledRounds++; fail(ctx, 'round did not finish'); }
      const uid = game.currentTurnPlayerId;
      const me = game.players.find(p => p.uid === uid);

      if (totalTurns === hostEndAtTurn) { act(ctx, 'p0', 'endGameByHost'); stats.hostEnds++; break; }
      if (totalTurns === hostRemoveAtTurn) {
        const target = game.players.find(p => p.uid !== 'p0' && p.status === 'ACTIVE' && !p.forfeited);
        if (target) { act(ctx, 'p0', 'removePlayerByHost', { targetUid: target.uid }); stats.hostRemovals++; continue; }
      }
      // A player quits mid-match (leaveGame forfeit): sometimes the current player mid-turn.
      if (totalTurns === leaveAtTurn) {
        const leaver = rand() < 0.5 ? me : (list => list[Math.floor(rand() * list.length)])(game.players.filter(p => !p.forfeited));
        if (leaver) {
          if (leaver === me && rand() < 0.5) act(ctx, uid, 'drawFromClosed');
          act(ctx, leaver.uid, 'leaveGame');
          stats.leavers++;
          if (!leaver.forfeited) fail(ctx, 'leaveGame did not forfeit the player');
          if (game.status === 'IN_PROGRESS' && game.currentTurnPlayerId === leaver.uid) fail(ctx, 'leaver still holds the turn');
          checkInvariants(ctx, 'leaveGame');
          continue;
        }
      }
      // Disconnected player: let the lease expire.
      if (uid === disconnector) {
        ctx.now += 181000; runTick(ctx); stats.disconnectEliminations++;
        continue;
      }
      // Illegal-move probes (should be rejected without mutation).
      if (rand() < 0.05) {
        const other = game.players.find(p => p.uid !== uid && p.status === 'ACTIVE');
        if (other) expectReject(ctx, other.uid, 'drawFromClosed', {}, 'out of turn');
        expectReject(ctx, uid, 'discardCard', { card: ctx.hands[uid].cards[0] }, 'discard before draw');
      }
      // Turn timeout
      if (game.turnDeadline && rand() < 0.03) { // timer 0 tables have a hidden 120 s cap
        // Connected clients keep heartbeating while the idle player's clock runs out.
        for (let t = ctx.now + 30000; t < Date.parse(game.turnDeadline) + 4001; t += 30000) {
          for (const p of game.players) {
            if (p.uid !== disconnector && !p.forfeited && game.status !== 'COMPLETED') play(game, ctx.deck, ctx.hands, p.uid, 'heartbeat', {}, t);
          }
        }
        ctx.now = Date.parse(game.turnDeadline) + 4001;
        const missesBefore = me.misses || 0;
        runTick(ctx);
        stats.timeouts++;
        if (me.misses !== missesBefore + 1) fail(ctx, 'timeout did not count a miss');
        if (me.misses >= 3 && me.status === 'ACTIVE' && game.status === 'IN_PROGRESS') fail(ctx, '3 misses did not eliminate');
        if (me.misses >= 3) stats.threeMissEliminations++;
        continue;
      }
      // Closed joker opening
      if (game.jokerMode === 'CLOSED' && !game.openedJokerPlayerUids.includes(uid) &&
          R.hasPureSequenceInHand(ctx.hands[uid].cards.map(R.cardFromInt)) && rand() < 0.7) {
        const r = act(ctx, uid, 'openClosedJoker');
        if (r?.response?.joker !== ctx.deck.joker) fail(ctx, 'openClosedJoker returned the wrong joker');
        stats.closedJokerOpens++;
      }
      // Drop: more likely as rounds drag on.
      const dropP = ctx.turnsThisRound > 120 ? 0.08 : (me.turnsPlayed || 0) === 0 ? 0.02 : 0.008;
      if (rand() < dropP) {
        const first = (me.turnsPlayed || 0) === 0;
        const r = act(ctx, uid, 'dropGame');
        const expected = first ? game.firstDropPenalty : game.middleDropPenalty;
        if (r.response.penalty !== expected) fail(ctx, `drop penalty ${r.response.penalty} != ${expected}`);
        stats.drops++; first ? stats.firstDrops++ : stats.middleDrops++;
        continue;
      }
      // Draw
      const jk = joker(ctx, uid);
      const handCards = ctx.hands[uid].cards.map(R.cardFromInt);
      const top = game.openPile.at(-1);
      const topCard = top == null ? null : R.cardFromInt(top);
      const wantOpen = topCard && (R.isJoker(topCard, jk) || keepScore(topCard, [...handCards, topCard], jk) >= 30);
      if (wantOpen) {
        act(ctx, uid, 'drawFromOpen');
        stats.openDraws++;
        expectReject(ctx, uid, 'discardCard', { card: top }, 'discard the card just taken from open pile');
      } else {
        const r = act(ctx, uid, 'drawFromClosed');
        if (!ctx.hands[uid].cards.includes(r.response.drawnCard)) fail(ctx, 'drawn card not in hand');
        stats.closedDraws++;
      }
      // Declare?
      const plan = tryDeclare(ctx, uid);
      if (plan) {
        const r = act(ctx, uid, 'declareGame', { card: plan.discard, groups: plan.groups });
        if (!r.response.isValid) fail(ctx, 'engine rejected a declaration the harness proved valid', { groups: plan.groups });
        stats.validDeclares++;
        continue;
      }
      // Occasional invalid declaration (wrong show)
      if (rand() < 0.01) {
        const discard = chooseDiscard(ctx, uid);
        const rest = ctx.hands[uid].cards.filter(x => x !== discard);
        const r = act(ctx, uid, 'declareGame', { card: discard, groups: [rest] });
        if (r.response.isValid) {
          stats.validDeclares++;
        } else {
          stats.invalidDeclares++;
          if (me.status !== 'WRONG_SHOW' && game.status === 'IN_PROGRESS') fail(ctx, 'invalid declare did not mark WRONG_SHOW');
        }
        continue;
      }
      act(ctx, uid, 'discardCard', { card: chooseDiscard(ctx, uid) });
    }
    stats.games++;
    if (game.status === 'COMPLETED') stats.completed++;
    stats.maxRoundsInMatch = Math.max(stats.maxRoundsInMatch, game.currentRound);
    stats.poolEliminations += game.players.filter(p => p.status === 'ELIMINATED').length;
    return { ok: true, rounds: game.currentRound };
  } catch (e) {
    if (!e.message.startsWith('INVARIANT')) {
      failures.push({ config, seed, round: ctx.game?.currentRound, turn: ctx.game?.turnNumber,
        message: `engine threw: ${e.message}`, stack: e.stack.split('\n').slice(0, 4).join(' | ') });
    }
    return { ok: false };
  } finally {
    Math.random = origRandom;
  }
}

// ---------- main ----------
// Replay one failing match: REPLAY='{"players":2,"mode":"Pool 101","joker":"CLOSED","timer":0}' REPLAY_SEED=1006
if (process.env.REPLAY) {
  globalThis.SIM_TRACE = true;
  const r = playMatch(JSON.parse(process.env.REPLAY), Number(process.env.REPLAY_SEED));
  console.log(JSON.stringify({ result: r, failures }, null, 2));
  process.exit(failures.length ? 1 : 0);
}
const t0 = performance.now();
let seed = 1000;
for (let players = 2; players <= 6; players++) {
  for (const mode of MODES) {
    for (const jokerMode of JOKERS) {
      for (const timer of TIMERS) {
        const config = { players, mode, joker: jokerMode, timer };
        const key = `${players}P | ${mode} | ${jokerMode} | timer ${timer || 'off'}`;
        const row = perConfig[key] = { played: 0, passed: 0, rounds: 0 };
        for (let g = 0; g < GAMES_PER_CONFIG; g++) {
          const r = playMatch(config, seed++);
          row.played++;
          if (r.ok) { row.passed++; row.rounds += r.rounds; }
        }
      }
    }
  }
}
const seconds = ((performance.now() - t0) / 1000).toFixed(1);
const summary = { seconds, gamesPerConfig: GAMES_PER_CONFIG, configs: Object.keys(perConfig).length, stats,
  failureCount: failures.length, failures: failures.slice(0, 50), perConfig };
if (REPORT_PATH) fs.writeFileSync(REPORT_PATH, JSON.stringify(summary, null, 2));
console.log(JSON.stringify({ ...summary, perConfig: undefined, failures: failures.slice(0, 15) }, null, 2));
process.exitCode = failures.length ? 1 : 0;
