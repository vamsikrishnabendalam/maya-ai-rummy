// Concurrency stress test for the multiplayer / economy Cloud Functions.
//
// Loads the real index.js with firebase-admin / firebase-functions redirected to
// the in-memory fake in ./fake_firestore.js (optimistic serializable transactions
// with seeded random interleavings), then plays full matches where every client
// acts concurrently: duplicate taps, retries of in-flight calls, lost replies,
// tick storms (all players + the scheduler), timeouts racing moves, drops at turn
// boundaries, leavers, host removals / cancellations, settlement racing the next
// deal, concurrent joins to full tables and wallet debits/credits racing fees and
// payouts. After every settle point it checks card, turn, liveness, ledger and
// at-most-once invariants.
//
// Run:     node test/race.sim.js [matches=60] [firstSeed=1]
// Replay:  node test/race.sim.js 1 <seed>        (TRACE=1 to print every call)
'use strict';

const crypto = require('node:crypto');

// ---------------------------------------------------------------- determinism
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
let rand = rng(1);
const ri = n => Math.floor(rand() * n);
const pick = list => list[ri(list.length)];
Math.random = () => rand();
crypto.randomInt = (a, b) => {
  const [min, max] = b === undefined ? [0, a] : [a, b];
  return min + Math.floor(rand() * (max - min));
};
const BASE_TIME = Date.parse('2026-12-10T10:00:00Z');
const clock = { now: BASE_TIME };
Date.now = () => clock.now;

const { FakeFirestore, installModuleMocks, HttpsError, clone } = require('./fake_firestore');
const db = new FakeFirestore({ rand: () => rand(), maxHops: 3, maxAttempts: 5 });
installModuleMocks(db);
const api = require('../index.js');
const R = require('../engine/rummyRules');

const MATCHES = Number(process.argv[2] || 60);
const FIRST_SEED = Number(process.argv[3] || 1);
const TRACE = Boolean(process.env.TRACE);
const MODES = ['Points Rummy', 'Pool 101', 'Pool 201', 'Best of 2 Deals'];
const TIMERS = [0, 15, 30, 45, 60];
const MAX_STEPS = 6000;
const MAX_ROUNDS = 40;
const MAX_TURNS_PER_ROUND = 400;

// ---------------------------------------------------------------- reporting
const failures = [];
const stats = {
  matches: 0, completed: 0, cancelled: 0, lobbyOnly: 0, rounds: 0, steps: 0, calls: 0,
  okCalls: 0, rejected: 0, aborted: 0, internal: 0, dupGroups: 0, sameIdGroups: 0, lostReplies: 0,
  tickStorms: 0, timeoutRaces: 0, leavers: 0, hostRemovals: 0, hostEnds: 0, submissions: 0,
  validDeclares: 0, invalidDeclares: 0, drops: 0, overflowJoinRejects: 0, walletRaces: 0,
  lobbyLeaves: 0, kicks: 0, hostLobbyLeaves: 0, startRaces: 0, nextRoundRaces: 0,
  byPlayers: {}, byMode: {}, byTimer: {}, byEntry: {}, byJoker: {},
};
const rejectionHistogram = {};
const internalHistogram = {};

class Invariant extends Error {}
function fail(ctx, message, extra = {}) {
  const entry = { seed: ctx.seed, cfg: ctx.cfgLabel, phase: ctx.phase, step: ctx.step, message, ...extra };
  failures.push(entry);
  throw new Invariant(message);
}
function softFail(ctx, message, extra = {}) {
  failures.push({ seed: ctx.seed, cfg: ctx.cfgLabel, phase: ctx.phase, step: ctx.step, message, ...extra });
}

// ---------------------------------------------------------------- calls
let actionCounter = 0;
const newActionId = ctx => `a${ctx.seed}_${++actionCounter}`;
const strip = value => { if (value && typeof value === 'object') { const { serverNow, ...rest } = value; return rest; } return value; };

async function call(ctx, name, user, data = {}) {
  stats.calls++;
  await db.hop(4); // client -> server latency
  const context = user ? { auth: { uid: user.uid, token: clone(user.token) } } : {};
  let out;
  try {
    const value = await api[name](clone(data), context);
    out = { ok: true, value: value === undefined ? null : JSON.parse(JSON.stringify(value)) };
    stats.okCalls++;
  } catch (error) {
    if (error instanceof HttpsError) {
      stats.rejected++;
      const key = `${name}${data.action ? `:${data.action}` : ''} -> ${error.code}: ${error.message}`;
      rejectionHistogram[key] = (rejectionHistogram[key] || 0) + 1;
      out = { ok: false, code: error.code, message: error.message };
    } else if (error?.code === 10) {
      stats.aborted++;
      out = { ok: false, code: 'aborted', message: error.message };
    } else {
      stats.internal++;
      const key = `${name}${data.action ? `:${data.action}` : ''} -> ${error?.message}`;
      internalHistogram[key] = (internalHistogram[key] || 0) + 1;
      softFail(ctx, `INTERNAL error from ${name}${data.action ? `:${data.action}` : ''}: ${error?.message}`,
        { stack: String(error?.stack).split('\n').slice(0, 5).join(' | ') });
      out = { ok: false, code: 'internal', message: error?.message };
    }
  }
  await db.hop(2); // server -> client latency
  if (TRACE) console.log(`[${ctx.seed}:${ctx.step}] ${user?.uid || 'sched'} ${name}${data.action ? `:${data.action}` : ''}`,
    out.ok ? JSON.stringify(strip(out.value)).slice(0, 160) : `ERR ${out.code} ${out.message}`);
  return out;
}

// Sends one logical client action, possibly as a duplicate tap (distinct action
// IDs), an in-flight retry (same ID, concurrent), or a lost reply (same ID,
// re-sent after the first reply). Checks replay consistency / at-most-once.
const GUARDED = new Set(['drawFromClosed', 'drawFromOpen', 'discardCard', 'dropGame', 'declareGame']);
async function send(ctx, user, action, data, { allowDup = true } = {}) {
  const mode = !allowDup ? 'single' : pick(['single', 'single', 'doubleTap', 'retry', 'lostReply']);
  const useNamed = GUARDED.has(action) && rand() < 0.2; // exercise the per-action callables too
  const fire = actionId => useNamed
    ? call(ctx, action, user, { gameId: ctx.gameId, ...data, actionId })
    : call(ctx, 'gameAction', user, { gameId: ctx.gameId, action, ...data, actionId });
  if (mode === 'single') return fire(newActionId(ctx));
  if (mode === 'doubleTap') {
    stats.dupGroups++;
    const results = await Promise.all(Array.from({ length: 2 + ri(2) }, () => fire(newActionId(ctx))));
    const ok = results.filter(r => r.ok);
    if (GUARDED.has(action) && data.expectedTurnNumber != null && ok.length > 1) {
      fail(ctx, `double tap of ${action} applied ${ok.length} times`, { responses: ok.map(r => strip(r.value)) });
    }
    return ok[0] || results[0];
  }
  const id = newActionId(ctx);
  let results;
  if (mode === 'retry') {
    stats.sameIdGroups++;
    results = await Promise.all(Array.from({ length: 2 + ri(2) }, () => fire(id)));
  } else {
    stats.lostReplies++;
    const first = await fire(id);
    results = [first, await fire(id)];
  }
  const ok = results.filter(r => r.ok);
  for (const r of ok) {
    if (JSON.stringify(strip(r.value)) !== JSON.stringify(strip(ok[0].value))) {
      fail(ctx, `same actionId for ${action} produced different replies`, { replies: ok.map(r2 => strip(r2.value)) });
    }
  }
  // A rejected original followed by an accepted retry is fine only if the original
  // was rejected (no receipt); an accepted original must be replayed, never rejected.
  if (mode === 'lostReply' && results[0].ok && !results[1].ok && results[1].code !== 'aborted') {
    fail(ctx, `re-sent ${action} with the same actionId was rejected after the original succeeded`, { second: results[1] });
  }
  return ok[0] || results[0];
}

// ---------------------------------------------------------------- bot (copied from game_matrix.sim.js)
function popcount(x) { let c = 0; while (x) { x &= x - 1; c++; } return c; }
function melds(cards, jk) {
  const out = [];
  for (let mask = 1; mask < (1 << cards.length); mask++) {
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
const rankIdx = r => R.RANKS.indexOf(r);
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
function clientJoker(g, hand) {
  if (g.jokerMode !== 'CLOSED') return g.openJoker == null ? null : R.cardFromInt(g.openJoker);
  return hand?.revealedJoker != null ? R.cardFromInt(hand.revealedJoker) : null;
}
function chooseDiscard(ids, forbidden, jk) {
  const cards = ids.map(R.cardFromInt);
  let best = null;
  for (let i = 0; i < ids.length; i++) {
    if (ids[i] === forbidden) continue;
    const sc = keepScore(cards[i], cards, jk);
    if (!best || sc < best.sc) best = { id: ids[i], sc };
  }
  return best.id;
}
function tryDeclare(ids, jk, realJoker) {
  const cards = ids.map(R.cardFromInt);
  if (cards.filter(c => keepScore(c, cards, jk) < 20).length > 2) return null;
  for (const discard of ids) {
    const rest = ids.filter(x => x !== discard);
    const j = R.hasPureSequenceInHand(rest.map(R.cardFromInt)) ? R.cardFromInt(realJoker) : jk;
    const groups = findDeclaration(rest, j);
    if (groups) return { discard, groups };
  }
  return null;
}

// ---------------------------------------------------------------- state access
const gamePath = ctx => `games/${ctx.gameId}`;
const readGame = ctx => db.raw(gamePath(ctx));
const readHand = (ctx, uid) => db.raw(`${gamePath(ctx)}/privateHands/${uid}`);
const readTable = ctx => db.raw(`tables/${ctx.tableId}`);
const ledger = () => db.rawList('coinTransactions').map(d => ({ id: d.id, ...d.data }));

// ---------------------------------------------------------------- invariants
function checkWallets(ctx) {
  const entries = ledger();
  const ids = new Set();
  for (const e of entries) {
    if (e.transactionId !== e.id) fail(ctx, 'ledger id mismatch', { e });
    if (ids.has(e.id)) fail(ctx, 'duplicate ledger id', { e });
    ids.add(e.id);
    if (e.balanceAfter !== e.balanceBefore + e.amount || e.balanceAfter < 0) fail(ctx, 'ledger entry arithmetic wrong', { e });
  }
  for (const u of db.rawList('users')) {
    const mine = entries.filter(e => e.uid === u.id);
    const sum = mine.reduce((s, e) => s + e.amount, 0);
    const coins = u.data.coins || 0;
    if (coins !== sum) fail(ctx, `wallet ${u.id} holds ${coins} but ledger sums to ${sum}`, { entries: mine.map(e => [e.id, e.amount]) });
    if (coins < 0) fail(ctx, `negative wallet ${u.id}`);
    const earned = mine.reduce((s, e) => s + Math.max(0, e.amount), 0);
    const spent = mine.reduce((s, e) => s + Math.max(0, -e.amount), 0);
    if ((u.data.lifetimeCoinsEarned || 0) !== earned || (u.data.lifetimeCoinsSpent || 0) !== spent) {
      fail(ctx, `lifetime coin totals for ${u.id} disagree with ledger`, { earned, spent, profile: [u.data.lifetimeCoinsEarned, u.data.lifetimeCoinsSpent] });
    }
  }
  return entries;
}

// Coins held by the table / game prize pool according to the ledger.
function poolHeld(ctx, entries) {
  const gid = ctx.gameId;
  let held = 0;
  for (const e of entries) {
    // Entry fees and the creation fee are both held by the table; leave refunds may
    // return both in one entry (host leaving an empty table), so account for them together.
    if ((e.type === 'TABLE_ENTRY_FEE' || e.type === 'TABLE_CREATION_FEE') && e.referenceId === ctx.tableId) held -= e.amount;
    if (e.type === 'GAME_REFUND' && (e.referenceId === ctx.tableId || (gid && e.referenceId === gid))) held -= e.amount;
    if (e.type === 'GAME_WIN_PRIZE' && gid && e.referenceId === gid) held -= e.amount;
  }
  return held;
}

function checkTable(ctx, entries) {
  const t = readTable(ctx);
  if (!t) fail(ctx, 'table document disappeared');
  const uids = t.players.map(p => p.uid);
  const seats = t.players.map(p => p.seatIndex);
  if (new Set(uids).size !== uids.length) fail(ctx, 'duplicate player in table', { uids });
  if (new Set(seats).size !== seats.length || seats.some(s => s < 0 || s >= t.maxPlayers)) fail(ctx, 'bad seat indices', { seats });
  if (t.players.length > t.maxPlayers) fail(ctx, `table over capacity ${t.players.length}/${t.maxPlayers}`);
  if (t.playerCount !== t.players.length) fail(ctx, 'playerCount out of sync', { playerCount: t.playerCount, n: t.players.length });
  if (t.status === 'WAITING' || t.status === 'ABANDONED') {
    if (t.players.length && !uids.includes(t.hostUid)) fail(ctx, 'host is not seated', { hostUid: t.hostUid, uids });
    if (t.players.filter(p => p.isHost).length !== (t.players.length ? 1 : 0)) fail(ctx, 'isHost flags wrong', { players: t.players });
  }
  const code = db.raw(`roomCodes/${t.roomCode}`);
  if (!code || code.tableId !== ctx.tableId) fail(ctx, 'room code reservation missing');
  if (t.entryType === 'COIN') {
    const held = poolHeld(ctx, entries);
    const game = ctx.gameId ? readGame(ctx) : null;
    if (!ctx.gameId || (t.status === 'WAITING' && t.activeGameId == null && game?.status === 'COMPLETED')) {
      if (!ctx.gameId && t.status === 'WAITING' && t.prizePool !== t.entryCoins * t.players.length) {
        fail(ctx, `prizePool ${t.prizePool} != entry x seated (${t.entryCoins} x ${t.players.length})`);
      }
    }
    let expected;
    if (!game) expected = t.status === 'ABANDONED' ? 0 : t.prizePool + (t.creationFee || 0);
    else expected = (game.status === 'COMPLETED' ? 0 : game.prizePool) + (t.creationFee || 0);
    if (held !== expected) fail(ctx, `${ctx.deleted ? '[after deleteAccount] ' : ''}coin pool: ledger holds ${held}, expected ${expected}`, { tableStatus: t.status, gameStatus: game?.status });
    if (!game && t.status === 'WAITING') {
      for (const u of ctx.users) {
        const fees = entries.filter(e => e.uid === u.uid && e.referenceId === ctx.tableId);
        const net = -fees.filter(e => e.type === 'TABLE_ENTRY_FEE').reduce((s, e) => s + e.amount, 0)
          - fees.filter(e => e.type === 'GAME_REFUND' && e.id.startsWith('refund_')).reduce((s, e) => s + e.amount, 0);
        const want = uids.includes(u.uid) ? t.entryCoins : 0;
        if (net !== want) fail(ctx, `${u.uid} has net entry fee ${net}, expected ${want}`, { fees: fees.map(e => [e.id, e.amount]) });
      }
    }
  }
  return t;
}

function checkGame(ctx) {
  const g = readGame(ctx);
  if (!g) fail(ctx, 'game document missing');
  const deck = db.raw(`${gamePath(ctx)}/serverState/deck`);
  const hands = Object.fromEntries(g.players.map(p => [p.uid, readHand(ctx, p.uid)]));
  const label = `${g.status}/${g.phase} r${g.currentRound} t${g.turnNumber}`;
  // monotonicity / terminal state
  const prev = ctx.prevGame;
  if (prev) {
    if (g.currentRound < prev.currentRound) fail(ctx, `round went backwards ${prev.currentRound} -> ${g.currentRound}`);
    if (g.currentRound === prev.currentRound && g.turnNumber < prev.turnNumber) fail(ctx, `turn number went backwards ${prev.turnNumber} -> ${g.turnNumber}`);
    if (prev.status === 'COMPLETED' && JSON.stringify(g) !== ctx.completedJson) fail(ctx, 'game document changed after COMPLETED');
  }
  // cards
  const cards = [...Object.values(hands).flatMap(h => h?.cards || []), ...g.openPile, ...deck.hiddenCards, deck.joker,
    ...(g.finishCard == null ? [] : [g.finishCard])];
  const unique = new Set(cards);
  if (unique.size !== cards.length) fail(ctx, `${label}: duplicated card (${cards.length - unique.size})`);
  const dealt = g.players.filter(p => (hands[p.uid]?.cards.length || 0) > 0).length;
  const shoe = dealt <= 2 ? 54 : 108;
  if (cards.length !== shoe || cards.some(c => !Number.isInteger(c) || c < 0 || c >= shoe)) {
    fail(ctx, `${label}: physical cards ${cards.length} do not form a ${shoe}-card shoe`);
  }
  if (g.closedDeckRemaining !== deck.hiddenCards.length) fail(ctx, `${label}: closedDeckRemaining out of sync`);
  for (const p of g.players) {
    const h = hands[p.uid];
    if (!h) fail(ctx, `${label}: hand document missing for ${p.uid}`);
    if (p.cardCount !== h.cards.length) fail(ctx, `${label}: cardCount ${p.cardCount} != hand ${h.cards.length} for ${p.uid}`);
    if (h.version !== p.handVersion || h.round !== g.currentRound) {
      fail(ctx, `${label}: hand version/round incoherent for ${p.uid}`, { hand: [h.version, h.round], player: p.handVersion });
    }
    if (!Number.isFinite(p.score) || p.score < 0) fail(ctx, `${label}: bad score ${p.score}`);
    if (p.status !== 'ACTIVE' && ![0, 13].includes(h.cards.length)) fail(ctx, `${label}: ${p.status} player ${p.uid} holds ${h.cards.length}`);
  }
  if (g.status === 'IN_PROGRESS') {
    const cur = g.players.find(p => p.uid === g.currentTurnPlayerId);
    if (!cur || cur.status !== 'ACTIVE') fail(ctx, `${label}: current player not ACTIVE (${cur?.status})`);
    if (g.players.filter(p => p.status === 'ACTIVE').length < 2) fail(ctx, `${label}: fewer than 2 active players in progress`);
    for (const p of g.players.filter(x => x.status === 'ACTIVE')) {
      const want = p.uid === cur.uid && g.phase === 'DISCARD_PHASE' ? 14 : 13;
      if (hands[p.uid].cards.length !== want) fail(ctx, `${label}: ${p.uid} holds ${hands[p.uid].cards.length}, expected ${want}`);
    }
    // Every turn has a deadline; "no limit" tables get a hidden 120 s server cap.
    if (!g.turnDeadline) fail(ctx, `${label}: turn has no deadline`);
  }
  if (g.status === 'DECLARING') {
    if (!g.players.some(p => p.uid === g.declaringPlayerId) || g.finishCard == null || !g.declarationDeadline) fail(ctx, `${label}: incomplete declaration state`);
  }
  if (g.status !== 'COMPLETED' && !g.nextWakeAt) fail(ctx, `${label}: no nextWakeAt — scheduler would never advance this game`);
  if (g.status === 'COMPLETED' && g.nextWakeAt) fail(ctx, `${label}: completed game still has nextWakeAt`);
  // log / actions
  const log = g.actionLog;
  for (let i = 1; i < log.length; i++) if (log[i].seq !== log[i - 1].seq + 1) fail(ctx, `${label}: actionLog seq gap`);
  const actionDocs = db.rawList(`${gamePath(ctx)}/actions`).map(a => a.data).sort((a, b) => a.seq - b.seq);
  const last = log.at(-1)?.seq || 0;
  if (actionDocs.length !== last || actionDocs.some((a, i) => a.seq !== i + 1)) fail(ctx, `${label}: actions collection not contiguous 1..${last} (${actionDocs.length})`);
  checkLogGrammar(ctx, actionDocs);
  if (g.status === 'COMPLETED' && (!prev || prev.status !== 'COMPLETED')) ctx.completedJson = JSON.stringify(g);
  ctx.prevGame = g;
  return { g, deck, hands };
}

// Each logical action is applied at most once (per round / per turn).
function checkLogGrammar(ctx, actions) {
  let round = 0;
  let perRound = new Map();
  const drawn = new Map(); // uid -> drew and has not finished the turn
  let terminal = 0;
  for (const a of actions) {
    if (a.type === 'GAME_STARTED' || a.type === 'ROUND_STARTED') {
      round++; perRound = new Map(); drawn.clear(); continue;
    }
    const key = `${a.type}:${a.playerId || ''}`;
    perRound.set(key, (perRound.get(key) || 0) + 1);
    if (['DROP', 'FINAL_HAND_SUBMITTED', 'CLOSED_JOKER_OPENED', 'DECLARE_VALID', 'PLAYER_ELIMINATED', 'DECLARE_INVALID'].includes(a.type) && perRound.get(key) > 1) {
      fail(ctx, `log: ${a.type} for ${a.playerId} applied twice in round ${round}`);
    }
    if ([...perRound.keys()].filter(k => k.startsWith('DECLARE_VALID:')).length > 1) fail(ctx, `log: two valid declarations in round ${round}`);
    if (a.type === 'DRAW_OPEN' || a.type === 'DRAW_CLOSED') {
      if (drawn.get(a.playerId)) fail(ctx, `log: ${a.playerId} drew twice in one turn (round ${round}, seq ${a.seq})`);
      drawn.set(a.playerId, true);
    }
    if (['DISCARD', 'DECLARE_VALID', 'DECLARE_INVALID', 'TURN_TIMEOUT', 'PLAYER_ELIMINATED'].includes(a.type)) drawn.delete(a.playerId);
    if (a.type === 'GAME_COMPLETED' || a.type === 'HOST_ENDED_GAME') terminal++;
  }
  if (terminal > 1) fail(ctx, 'log: match terminated more than once');
}

function checkHistory(ctx, g) {
  const rounds = g.roundHistory.map(r => r.round);
  if (new Set(rounds).size !== rounds.length) fail(ctx, `round settled twice: ${rounds}`);
  for (const r of g.roundHistory) if (r.round > g.currentRound) fail(ctx, 'history from the future');
}

function checkAll(ctx) {
  const entries = checkWallets(ctx);
  checkTable(ctx, entries);
  if (ctx.gameId) {
    const s = checkGame(ctx);
    checkHistory(ctx, s.g);
    return s;
  }
  return null;
}

// ---------------------------------------------------------------- helpers
function makeUsers(ctx, count) {
  return Array.from({ length: count }, (_, i) => ({
    uid: `u${i}`, name: `Player ${i}`,
    token: { email: `u${i}@example.test`, email_verified: true, name: `Player ${i}`, firebase: { sign_in_provider: 'google.com' } },
  }));
}
const admin = { uid: 'admin1', token: { email: 'ops@example.test', email_verified: true, role: 'ADMIN', firebase: { sign_in_provider: 'password' } } };

async function walletRace(ctx, users) {
  stats.walletRaces++;
  const ops = [];
  for (const u of users) {
    if (rand() < 0.4) ops.push(call(ctx, 'claimDailyReward', u), call(ctx, 'claimDailyReward', u));
    if (rand() < 0.4) {
      const amount = rand() < 0.5 ? 1 + ri(500) : -(1 + ri(300));
      ops.push(call(ctx, 'adminAdjustCoins', admin, { targetUid: u.uid, amount, reason: 'race test' }));
    }
  }
  return ops;
}

async function advanceTime(ctx, ms, active) {
  // Real clients heartbeat while time passes; jump in <=15 s slices.
  while (ms > 0) {
    const d = Math.min(ms, 15000);
    clock.now += d;
    ms -= d;
    if (ctx.gameId && active.length) {
      await Promise.all(active.map(u => call(ctx, 'updatePresence', u, { gameId: ctx.gameId, connected: true })));
    }
  }
}

async function tickStorm(ctx, active, withScheduler = true) {
  stats.tickStorms++;
  const ops = active.map(u => call(ctx, 'gameAction', u, { gameId: ctx.gameId, action: 'tick' }));
  if (withScheduler) ops.push(runScheduler(ctx));
  return Promise.all(ops);
}

const schedulerErrors = [];
async function runScheduler(ctx) {
  const before = schedulerErrors.length;
  await api.advanceExpiredGames.run({});
  for (const [, reason] of schedulerErrors.slice(before)) {
    if (reason?.code === 10) { stats.aborted++; continue; }
    if (reason?.constructor?.name === 'GameError') continue;
    softFail(ctx, `scheduler INTERNAL error: ${reason?.message}`, { stack: String(reason?.stack).split('\n').slice(0, 4).join(' | ') });
  }
}
const origError = console.error;
console.error = (...args) => {
  if (args[0] === 'Game deadline update failed') schedulerErrors.push(args);
  else origError(...args);
};

// ---------------------------------------------------------------- one turn of the current player
async function playTurn(ctx, user, g) {
  const exp = { expectedRound: g.currentRound, expectedTurnNumber: g.turnNumber };
  const noGuard = rand() < 0.03; // older client without turn guards: only safety is asserted
  const guard = noGuard ? {} : exp;
  let hand = readHand(ctx, user.uid);
  const me = g.players.find(p => p.uid === user.uid);
  if (g.phase === 'DRAW_PHASE') {
    if (g.jokerMode === 'CLOSED' && !g.openedJokerPlayerUids.includes(user.uid) &&
        R.hasPureSequenceInHand(hand.cards.map(R.cardFromInt)) && rand() < 0.6) {
      await send(ctx, user, 'openClosedJoker', { expectedRound: g.currentRound });
    }
    ctx.turnsThisRound++;
    const dropP = ctx.turnsThisRound > 80 ? 0.12 : (me.turnsPlayed || 0) === 0 ? 0.03 : 0.01;
    if (rand() < dropP) {
      const r = await send(ctx, user, 'dropGame', guard);
      if (r.ok) stats.drops++;
      return;
    }
    const jk = clientJoker(g, hand);
    const top = g.openPile.at(-1);
    const topCard = top == null ? null : R.cardFromInt(top);
    const handCards = hand.cards.map(R.cardFromInt);
    const wantOpen = topCard && (R.isJoker(topCard, jk) || keepScore(topCard, [...handCards, topCard], jk) >= 30);
    const r = await send(ctx, user, wantOpen ? 'drawFromOpen' : 'drawFromClosed', guard);
    if (!r.ok) return;
  }
  const g2 = readGame(ctx);
  hand = readHand(ctx, user.uid);
  if (g2.status !== 'IN_PROGRESS' || g2.currentTurnPlayerId !== user.uid || g2.phase !== 'DISCARD_PHASE' ||
      g2.turnNumber !== exp.expectedTurnNumber || hand.cards.length !== 14) return;
  const deck = db.raw(`${gamePath(ctx)}/serverState/deck`);
  const jk = clientJoker(g2, hand);
  const plan = tryDeclare(hand.cards, jk, deck.joker);
  if (plan) {
    const r = await send(ctx, user, 'declareGame', { ...guard, card: plan.discard, groups: plan.groups });
    if (r.ok) {
      if (!r.value.isValid) fail(ctx, 'server rejected a declaration the harness proved valid', { groups: plan.groups });
      stats.validDeclares++;
    }
    return;
  }
  const discard = chooseDiscard(hand.cards, g2.cardDrawnFromOpenThisTurn, jk);
  if (rand() < 0.01) {
    const rest = hand.cards.filter(c => c !== discard);
    const r = await send(ctx, user, 'declareGame', { ...guard, card: discard, groups: [rest] });
    if (r.ok) r.value.isValid ? stats.validDeclares++ : stats.invalidDeclares++;
    return;
  }
  await send(ctx, user, 'discardCard', { ...guard, card: discard });
}

// ---------------------------------------------------------------- match
async function runMatch(seed) {
  rand = rng(seed * 7919 + 17);
  db.reset(() => rand());
  clock.now = BASE_TIME + (seed % 365) * 86400000;
  const players = 2 + (seed % 5);
  const mode = MODES[Math.floor(seed / 5) % 4];
  const jokerMode = Math.floor(seed / 20) % 2 ? 'CLOSED' : 'OPEN';
  const timer = pick(TIMERS);
  const entryType = rand() < 0.5 ? 'COIN' : 'FREE';
  const password = rand() < 0.3 ? 'secret-pass' : '';
  const ctx = {
    seed, phase: 'setup', step: 0, gameId: null, tableId: null, prevGame: null, turnsThisRound: 0,
    cfgLabel: `${players}P ${mode} ${jokerMode} timer=${timer} ${entryType}${password ? ' pw' : ''}`,
  };
  stats.matches++;
  for (const [k, v] of [['byPlayers', players], ['byMode', mode], ['byTimer', timer], ['byEntry', entryType], ['byJoker', jokerMode]]) {
    stats[k][v] = (stats[k][v] || 0) + 1;
  }
  const overflow = 1 + ri(2);
  const users = makeUsers(ctx, players + overflow);
  if (entryType === 'FREE' && rand() < 0.4) { // an anonymous guest without a wallet profile
    const guest = users.at(-1 - ri(2));
    guest.guest = true;
    guest.token = { name: guest.name, firebase: { sign_in_provider: 'anonymous' } };
    stats.guests = (stats.guests || 0) + 1;
  }
  ctx.users = users;
  try {
    // ---- accounts (duplicate profile creation must grant the welcome bonus once)
    ctx.phase = 'accounts';
    await Promise.all(users.filter(u => !u.guest).flatMap(u => Array.from({ length: 1 + ri(2) }, () =>
      call(ctx, 'createUserAccount', u, { name: u.name, dateOfBirth: '1990-01-01', country: 'India' }))));
    for (const u of users.filter(x => !x.guest)) {
      const prof = db.raw(`users/${u.uid}`);
      if (!prof) { // aborted twice under contention: client retries
        const r = await call(ctx, 'createUserAccount', u, { name: u.name, dateOfBirth: '1990-01-01', country: 'India' });
        if (!r.ok) fail(ctx, `could not create profile: ${r.message}`);
      }
    }
    checkWallets(ctx);
    for (const u of users.filter(x => !x.guest)) if (db.raw(`users/${u.uid}`).coins !== 5000) fail(ctx, `welcome bonus not exactly once for ${u.uid}`);

    // ---- create table (same actionId sent 1-3 times concurrently, then maybe re-sent)
    ctx.phase = 'createTable';
    const host = users[0];
    const tableReq = {
      actionId: newActionId(ctx), maxPlayers: players, gameMode: mode, turnTimerSeconds: timer, jokerMode,
      entryType, entryCoins: entryType === 'COIN' ? 100 * (1 + ri(5)) : 0, password, tableName: `Race ${seed}`,
    };
    let created = await Promise.all(Array.from({ length: 1 + ri(3) }, () => call(ctx, 'createTable', host, tableReq)));
    if (rand() < 0.3) created.push(await call(ctx, 'createTable', host, tableReq));
    const okCreates = created.filter(r => r.ok);
    if (!okCreates.length) {
      const r = await call(ctx, 'createTable', host, tableReq);
      if (!r.ok) fail(ctx, `createTable failed: ${r.message}`);
      okCreates.push(r);
    }
    for (const r of okCreates) if (JSON.stringify(r.value) !== JSON.stringify(okCreates[0].value)) fail(ctx, 'createTable retries returned different tables');
    const tables = db.rawList('tables');
    if (tables.length !== 1) fail(ctx, `createTable with one actionId created ${tables.length} tables`);
    ctx.tableId = okCreates[0].value.tableId;
    const roomCode = okCreates[0].value.roomCode;
    checkAll(ctx);

    // ---- joins: everyone (plus overflow users) at once, duplicates, leaves, kicks, wallet races
    ctx.phase = 'lobby';
    const joiners = users.slice(1);
    const lobbyOps = [];
    const joinReq = { roomCode, password };
    for (const u of joiners) {
      for (let k = 1 + ri(2); k > 0; k--) lobbyOps.push(call(ctx, 'joinTable', u, joinReq));
    }
    if (rand() < 0.3) {
      stats.lobbyLeaves++;
      const leaver = pick(joiners);
      lobbyOps.push((async () => {
        await db.hop(8);
        await call(ctx, 'leaveTable', leaver, { tableId: ctx.tableId });
        if (rand() < 0.7) await call(ctx, 'joinTable', leaver, joinReq);
      })());
    }
    if (rand() < 0.15) {
      stats.kicks++;
      const target = pick(joiners);
      lobbyOps.push((async () => { await db.hop(10); await call(ctx, 'kickPlayerFromTable', host, { tableId: ctx.tableId, targetUid: target.uid }); })());
    }
    if (rand() < 0.1) {
      stats.hostLobbyLeaves++;
      lobbyOps.push((async () => { await db.hop(6); await call(ctx, 'leaveTable', host, { tableId: ctx.tableId }); })());
    }
    if (entryType === 'COIN' || rand() < 0.3) lobbyOps.push(...await walletRace(ctx, users));
    if (rand() < 0.06) {
      // a seated/joining player deletes their account while the lobby fills up
      const victim = pick(joiners.filter(u => !u.guest));
      ctx.deleted = victim.uid;
      stats.accountDeletes = (stats.accountDeletes || 0) + 1;
      lobbyOps.push((async () => { await db.hop(6); await call(ctx, 'deleteAccount', victim, {}); })());
    }
    const joinResults = await Promise.all(lobbyOps);
    stats.overflowJoinRejects += joinResults.filter(r => r && !r.ok && r.code === 'resource-exhausted').length;
    let table = checkAll(ctx) && readTable(ctx) || readTable(ctx);
    // fill up to at least two seated players (sequentially, like a later arrival)
    for (const u of users) {
      table = readTable(ctx);
      if (table.status !== 'WAITING' || table.players.length >= Math.min(2, table.maxPlayers) && table.players.length >= 2) break;
      if (!table.players.some(p => p.uid === u.uid)) await call(ctx, 'joinTable', u, joinReq);
    }
    table = readTable(ctx);
    checkAll(ctx);
    if (table.status !== 'WAITING' || table.players.length < 2) {
      stats.lobbyOnly++;
      // everyone leaves; the table must refund everything
      await Promise.all(table.players.map(p => call(ctx, 'leaveTable', users.find(u => u.uid === p.uid), { tableId: ctx.tableId })));
      checkAll(ctx);
      return;
    }

    // ---- start: duplicate starts racing a leave and a late join
    ctx.phase = 'start';
    const starter = users.find(u => u.uid === table.hostUid);
    const startOps = Array.from({ length: 1 + ri(3) }, () => call(ctx, 'startGame', starter, { tableId: ctx.tableId }));
    if (rand() < 0.25) {
      stats.startRaces++;
      const other = pick(table.players.filter(p => p.uid !== starter.uid));
      startOps.push(call(ctx, 'leaveTable', users.find(u => u.uid === other.uid), { tableId: ctx.tableId }));
    }
    const outsider = users.find(u => !table.players.some(p => p.uid === u.uid));
    if (outsider && rand() < 0.3) startOps.push(call(ctx, 'joinTable', outsider, joinReq));
    const starts = (await Promise.all(startOps)).filter((r, i) => i < startOps.length && r.ok && r.value?.gameId);
    const games = db.rawList('games');
    if (games.length > 1) fail(ctx, `duplicate startGame created ${games.length} games`);
    if (new Set(starts.map(r => r.value.gameId)).size > 1) fail(ctx, 'startGame retries returned different games');
    if (!games.length) {
      table = readTable(ctx);
      if (table.players.length >= 2) {
        const r = await call(ctx, 'startGame', starter, { tableId: ctx.tableId });
        if (!r.ok && r.code !== 'aborted') fail(ctx, `startGame rejected: ${r.message}`);
      }
      if (!db.rawList('games').length) { stats.lobbyOnly++; checkAll(ctx); return; }
    }
    ctx.gameId = db.rawList('games')[0].id;
    table = readTable(ctx);
    // A lobby "leave" that races the start forfeits (or, before any move in a coin match, cancels) the game.
    const endedByRacingLeave = readGame(ctx).status === 'COMPLETED' && table.activeGameId == null;
    if (!endedByRacingLeave && (table.status !== 'PLAYING' || table.activeGameId !== ctx.gameId)) fail(ctx, 'table not linked to the started game');
    let g = readGame(ctx);
    if (JSON.stringify(g.playerUids) !== JSON.stringify(table.players.map(p => p.uid))) fail(ctx, 'game roster differs from table roster');
    if (g.prizePool !== table.prizePool) fail(ctx, 'game prize pool differs from table');
    const seated = g.players.map(p => users.find(u => u.uid === p.uid));
    const gamesPlayedBefore = Object.fromEntries(seated.map(u => [u.uid, db.raw(`users/${u.uid}`)?.gamesPlayed || 0]));
    checkAll(ctx);

    // ---- play
    ctx.phase = 'play';
    const hostUser = seated.find(u => u.uid === g.players.find(p => p.isHost).uid);
    const left = new Set();
    const leaveAt = rand() < 0.35 ? 3 + ri(60) : -1;
    const massLeaveAt = rand() < 0.06 ? 3 + ri(40) : -1; // everybody walks away: only the scheduler is left
    const hostEndAt = rand() < 0.08 ? 5 + ri(80) : -1;
    const removeAt = seated.length >= 3 && rand() < 0.15 ? 3 + ri(60) : -1;
    const walletAt = entryType === 'COIN' && rand() < 0.5 ? 2 + ri(40) : -1;
    let idle = 0;
    let lastSig = '';
    let lastRound = g.currentRound;
    for (ctx.step = 1; ; ctx.step++) {
      stats.steps++;
      g = readGame(ctx);
      if (g.status === 'COMPLETED') break;
      if (ctx.step > MAX_STEPS) fail(ctx, `match did not finish within ${MAX_STEPS} steps`, { status: g.status, round: g.currentRound });
      if (g.currentRound > MAX_ROUNDS) fail(ctx, `match exceeded ${MAX_ROUNDS} rounds`);
      if (g.currentRound !== lastRound) { lastRound = g.currentRound; ctx.turnsThisRound = 0; }
      if (ctx.turnsThisRound > MAX_TURNS_PER_ROUND) fail(ctx, `round ${g.currentRound} did not finish in ${MAX_TURNS_PER_ROUND} turns`);
      const active = () => seated.filter(u => !left.has(u.uid) && !g.players.find(p => p.uid === u.uid)?.forfeited);
      clock.now += 300 + ri(2500);
      const ops = [];
      // presence
      for (const u of active()) if (rand() < 0.5) ops.push(call(ctx, 'updatePresence', u, { gameId: ctx.gameId, connected: true }));
      // scheduled scenario events
      const leave = u => {
        left.add(u.uid);
        stats.leavers++;
        ops.push(call(ctx, 'leaveTable', u, { tableId: ctx.tableId }), call(ctx, 'updatePresence', u, { gameId: ctx.gameId, connected: false }));
      };
      if (ctx.step === leaveAt) {
        // prefer the player whose turn it is (leaving mid-turn); the host may leave too
        const candidates = active();
        const cur = candidates.find(u => u.uid === g.currentTurnPlayerId);
        if (candidates.length) leave(cur && rand() < 0.5 ? cur : pick(candidates));
      }
      if (ctx.step === massLeaveAt) { stats.massLeaves = (stats.massLeaves || 0) + 1; for (const u of active()) leave(u); }
      if (rand() < 0.01 && active().length > 1) {
        const target = pick(active().filter(u => u.uid !== hostUser.uid));
        if (target) ops.push(call(ctx, 'kickPlayerFromTable', hostUser, { tableId: ctx.tableId, targetUid: target.uid }).then(r => {
          if (r.ok && r.value.success && readGame(ctx).status !== 'COMPLETED') fail(ctx, 'kick succeeded on a table that is playing');
        }));
      }
      if (ctx.step === hostEndAt && !left.has(hostUser.uid)) {
        stats.hostEnds++;
        ops.push(send(ctx, hostUser, 'endGameByHost', {}));
      }
      if (ctx.step === removeAt && g.status === 'IN_PROGRESS' && !left.has(hostUser.uid)) {
        const targets = g.players.filter(p => p.uid !== hostUser.uid && p.status === 'ACTIVE' && !p.forfeited);
        const target = targets.find(p => p.uid === g.currentTurnPlayerId && rand() < 0.6) || targets[0];
        if (target) { stats.hostRemovals++; ops.push(send(ctx, hostUser, 'removePlayerByHost', { targetUid: target.uid })); }
      }
      if (ctx.step === walletAt) ops.push(...await walletRace(ctx, seated));

      if (g.status === 'IN_PROGRESS') {
        const current = seated.find(u => u.uid === g.currentTurnPlayerId);
        if (g.turnDeadline && rand() < 0.04) {
          // the turn times out while the player is still acting
          stats.timeoutRaces++;
          await advanceTime(ctx, Math.max(0, Date.parse(g.turnDeadline) + 4000 - clock.now + ri(1500)), active());
          ops.push(tickStorm(ctx, active()));
        }
        if (current && !left.has(current.uid)) ops.push(playTurn(ctx, current, g));
        for (const u of active()) {
          if (u.uid === g.currentTurnPlayerId) continue;
          const r = rand();
          // out-of-turn moves carrying the turn guard must always be rejected
          if (r < 0.06) ops.push(call(ctx, 'gameAction', u, { gameId: ctx.gameId, action: pick(['drawFromClosed', 'dropGame', 'drawFromOpen']),
            expectedRound: g.currentRound, expectedTurnNumber: g.turnNumber, actionId: newActionId(ctx) }).then(res => {
            if (res.ok && res.value.status !== 'COMPLETED') fail(ctx, `out-of-turn move by ${u.uid} accepted`, { res: res.value });
          }));
          else if (r < 0.1 && g.jokerMode === 'CLOSED') ops.push(send(ctx, u, 'openClosedJoker', { expectedRound: g.currentRound }));
        }
        if (rand() < 0.12) ops.push(tickStorm(ctx, active(), rand() < 0.5));
      } else if (g.status === 'DECLARING') {
        for (const p of g.players) {
          const u = seated.find(x => x.uid === p.uid);
          if (p.status !== 'ACTIVE' || p.uid === g.declaringPlayerId || g.submittedPlayerUids.includes(p.uid) || left.has(p.uid)) continue;
          if (rand() < 0.12) continue; // never submits: the deadline must settle the round
          const hand = readHand(ctx, p.uid);
          const groups = greedyGroups(hand.cards, clientJoker(g, hand));
          ops.push(send(ctx, u, 'submitFinalHand', { expectedRound: g.currentRound, groups }).then(r => { if (r.ok) stats.submissions++; }));
        }
        if (rand() < 0.3) {
          ops.push((async () => {
            await advanceTime(ctx, Math.max(0, Date.parse(g.declarationDeadline) - clock.now + ri(800)), []);
            await tickStorm(ctx, active());
          })());
        }
      } else if (g.status === 'ROUND_OVER') {
        stats.nextRoundRaces++;
        if (!left.has(hostUser.uid) && rand() < 0.6) {
          const n = 1 + ri(2);
          for (let k = 0; k < n; k++) ops.push(call(ctx, 'gameAction', hostUser, { gameId: ctx.gameId, action: 'nextRound', expectedRound: g.currentRound }));
        }
        if (rand() < 0.5) {
          ops.push((async () => {
            await advanceTime(ctx, Math.max(0, Date.parse(g.nextRoundStartTime) - clock.now + ri(500)), []);
            await tickStorm(ctx, active());
          })());
        }
      }
      await Promise.all(ops);
      const snap = checkAll(ctx);
      const sig = JSON.stringify([snap.g.status, snap.g.currentRound, snap.g.turnNumber, snap.g.phase, snap.g.actionLog.at(-1)?.seq]);
      if (sig === lastSig) idle++; else { idle = 0; lastSig = sig; }
      if (idle >= 3 && snap.g.status !== 'COMPLETED') {
        // Nobody is moving the game (leaver to act, missing submissions, ...). Let time pass
        // to the advertised wake-up time; the server must then make progress.
        const wake = Date.parse(snap.g.nextWakeAt);
        await advanceTime(ctx, Math.max(0, wake - clock.now + 1), active());
        await tickStorm(ctx, active());
        if (idle >= 12) {
          const after = readGame(ctx);
          const sig2 = JSON.stringify([after.status, after.currentRound, after.turnNumber, after.phase, after.actionLog.at(-1)?.seq]);
          if (sig2 === sig) fail(ctx, `livelock: no progress for ${idle} steps although nextWakeAt (${snap.g.nextWakeAt}) has passed`, { status: after.status, phase: after.phase, current: after.currentTurnPlayerId });
        }
      }
    }

    // ---- completion
    ctx.phase = 'completed';
    g = readGame(ctx);
    stats.rounds += g.roundHistory.length;
    const cancelled = g.actionLog.some(a => a.type === 'HOST_ENDED_GAME');
    cancelled ? stats.cancelled++ : stats.completed++;
    // late duplicates after completion must be harmless
    await Promise.all(seated.flatMap(u => [
      call(ctx, 'gameAction', u, { gameId: ctx.gameId, action: 'tick' }),
      call(ctx, 'updatePresence', u, { gameId: ctx.gameId, connected: true }),
      call(ctx, 'gameAction', u, { gameId: ctx.gameId, action: 'nextRound', expectedRound: g.currentRound }),
    ]).concat([runScheduler(ctx), call(ctx, 'startGame', starter, { tableId: ctx.tableId })]));
    const entries = ledger();
    const snap = checkAll(ctx);
    g = snap.g;
    table = readTable(ctx);
    const restarted = db.rawList('games').length > 1;
    if (!restarted && table.activeGameId !== null) fail(ctx, 'table still points at a completed game');
    if (!restarted && !['FINISHED', 'WAITING'].includes(table.status)) fail(ctx, `table left in ${table.status}`);
    const payouts = entries.filter(e => e.type === 'GAME_WIN_PRIZE' && e.referenceId === ctx.gameId);
    if (payouts.length > 1) fail(ctx, 'prize paid more than once');
    if (entryType === 'COIN' && !cancelled && g.winnerPlayerId && payouts.length !== 1) fail(ctx, 'COIN winner was not paid');
    if (payouts[0] && payouts[0].uid !== g.winnerPlayerId) fail(ctx, 'prize paid to someone other than the winner');
    // A player who deleted their account has no profile left to record stats on.
    for (const u of seated.filter(x => !x.guest && db.raw(`users/${x.uid}`))) {
      // a COIN match without a winner is voided (entry fees refunded, no stats)
      const voided = cancelled || (entryType === 'COIN' && !g.winnerPlayerId);
      const want = gamesPlayedBefore[u.uid] + (voided ? 0 : 1);
      const got = db.raw(`users/${u.uid}`)?.gamesPlayed || 0;
      if (got !== want) fail(ctx, `${u.uid} gamesPlayed ${got}, expected ${want} (stats applied ${got - gamesPlayedBefore[u.uid]} times)`);
    }
    if (!cancelled && g.winnerPlayerId) {
      const w = g.players.find(p => p.uid === g.winnerPlayerId);
      if (!w) fail(ctx, 'winner not seated');
      if (w.status === 'ELIMINATED' && mode !== 'Points Rummy') fail(ctx, 'eliminated player won the match');
    }
  } catch (error) {
    if (!(error instanceof Invariant)) {
      failures.push({ seed, cfg: ctx.cfgLabel, phase: ctx.phase, step: ctx.step, message: `HARNESS/UNCAUGHT: ${error.message}`,
        stack: String(error.stack).split('\n').slice(0, 5).join(' | ') });
    }
  }
}

// ---------------------------------------------------------------- main
(async () => {
  const t0 = Date.now.call ? process.hrtime.bigint() : 0n;
  for (let i = 0; i < MATCHES; i++) {
    await runMatch(FIRST_SEED + i);
    if (!TRACE && (i + 1) % 25 === 0) process.stderr.write(`  ${i + 1}/${MATCHES} matches, ${failures.length} failures\n`);
  }
  const seconds = Number(process.hrtime.bigint() - t0) / 1e9;
  const grouped = {};
  for (const f of failures) {
    const key = f.message.replace(/\b(u\d+|r\d+ t\d+|\d+)\b/g, '#');
    (grouped[key] ||= { count: 0, seeds: [], example: f }).count++;
    if (grouped[key].seeds.length < 8 && !grouped[key].seeds.includes(f.seed)) grouped[key].seeds.push(f.seed);
  }
  console.log(JSON.stringify({
    seconds: seconds.toFixed(1), matches: MATCHES, firstSeed: FIRST_SEED, stats,
    firestore: db.stats, failureCount: failures.length, failureKinds: grouped,
    internalErrors: internalHistogram,
    topRejections: Object.fromEntries(Object.entries(rejectionHistogram).sort((a, b) => b[1] - a[1]).slice(0, 40)),
  }, null, 2));
  process.exitCode = failures.length ? 1 : 0;
})();
