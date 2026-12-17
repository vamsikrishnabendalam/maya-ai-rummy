#!/usr/bin/env node
/*
 * Live multiplayer games against the LOCAL Firebase emulators.
 *
 * Bot players sign in on the Auth emulator and play complete matches through
 * the real callable Cloud Functions (real Firestore transactions), while the
 * driver injects concurrency chaos: duplicate taps, retried requests, tick
 * storms from every client, drops, wrong shows, late or missing submissions,
 * host removals. After every step it reads the authoritative state and checks
 * card conservation, turn ownership, hand sizes and coin-ledger sanity.
 *
 * Needs: firebase emulators:start --only auth,firestore,functions --project demo-maya-rummy
 * Usage: node test/live_bots.emu.js [matchesPerConfig=1] [filter]
 * It refuses to run against anything but the demo project on 127.0.0.1.
 */
process.env.FIRESTORE_EMULATOR_HOST ||= '127.0.0.1:8085';
process.env.FIREBASE_AUTH_EMULATOR_HOST ||= '127.0.0.1:9099';
const PROJECT = 'demo-maya-rummy';
if (!PROJECT.startsWith('demo-')) throw new Error('Emulator project only');

const admin = require('firebase-admin');
const R = require('../engine/rummyRules');
admin.initializeApp({ projectId: PROJECT });
const db = admin.firestore();
const FN = `http://127.0.0.1:5001/${PROJECT}/us-central1/`;
const AUTH = 'http://127.0.0.1:9099/identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=demo';

const perConfig = Number(process.argv[2] || 1);
const filter = process.argv[3] || '';
const sleep = ms => new Promise(r => setTimeout(r, ms));
const rand = () => Math.random();
const pick = a => a[Math.floor(rand() * a.length)];
let actionSeq = 0;
const newActionId = () => `a${Date.now().toString(36)}${(actionSeq++).toString(36)}`;

const stats = { matches: 0, completed: 0, rounds: 0, actions: 0, rejected: 0, dupTaps: 0, retries: 0,
  tickStorms: 0, drops: 0, wrongShows: 0, declares: 0, submits: 0, missedSubmits: 0, removals: 0,
  idleTimeouts: 0, failures: [] };

// ---------- transport ----------
async function call(name, token, data) {
  stats.actions++;
  const res = await fetch(FN + name, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${token}` },
    body: JSON.stringify({ data }),
  });
  const body = await res.json().catch(() => ({}));
  if (body.error) {
    const e = new Error(`${name}: ${body.error.message}`);
    e.status = body.error.status;
    throw e;
  }
  return body.result;
}
const tryCall = async (...args) => {
  try { return await call(...args); } catch (e) {
    if (e.status === 'INTERNAL' || e.status === 'UNKNOWN') throw e; // server crash = bug
    stats.rejected++; return { rejected: e.message };
  }
};
const game$ = (uid, gameId, action, input = {}, actionId = newActionId()) =>
  ({ gameId, action, actionId, ...input });

// ---------- users ----------
async function makeUser(i) {
  const email = `bot${i}.${Date.now().toString(36)}${Math.floor(rand() * 1e6)}@example.test`;
  const password = 'bot-password-1';
  const u = await admin.auth().createUser({ email, password, emailVerified: true, displayName: `Bot ${i}` });
  const res = await fetch(AUTH, { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ email, password, returnSecureToken: true }) });
  const { idToken } = await res.json();
  await call('createUserAccount', idToken, { name: `Bot ${i}`, dateOfBirth: '1990-01-01', country: 'India' });
  return { uid: u.uid, token: idToken, name: `Bot ${i}` };
}

// ---------- state ----------
async function readState(gameId, players) {
  const ref = db.collection('games').doc(gameId);
  const [g, d, ...hs] = await Promise.all([ref.get(), ref.collection('serverState').doc('deck').get(),
    ...players.map(p => ref.collection('privateHands').doc(p.uid).get())]);
  const hands = {};
  players.forEach((p, i) => { hands[p.uid] = hs[i].exists ? hs[i].data() : { cards: [] }; });
  return { game: g.data(), deck: d.data(), hands };
}

function fail(ctx, message, extra = {}) {
  const f = { config: ctx.label, gameId: ctx.gameId, round: ctx.game?.currentRound, turn: ctx.game?.turnNumber,
    status: ctx.game?.status, message, ...extra };
  stats.failures.push(f);
  console.log('  FAIL', JSON.stringify(f));
}

function checkInvariants(ctx, s) {
  const { game, deck, hands } = s;
  if (!game) return fail(ctx, 'game doc missing');
  if (['IN_PROGRESS', 'DECLARING'].includes(game.status)) {
    const cards = [...Object.values(hands).flatMap(h => h.cards || []), ...game.openPile,
      ...(deck.hiddenCards || []), deck.joker, ...(game.finishCard == null ? [] : [game.finishCard])];
    const uniq = new Set(cards);
    if (uniq.size !== cards.length) fail(ctx, 'duplicate physical card', { dupes: cards.length - uniq.size });
    // The server deals one deck when <=2 players are dealt into the round, two otherwise
    // (pool eliminations can shrink the table between rounds). Fix the shoe size per round.
    const roundKey = `${game.currentRound}`;
    if (ctx.shoeRound !== roundKey) {
      const dealt = game.players.filter(p => !p.forfeited && p.status !== 'ELIMINATED').length;
      ctx.shoe = dealt <= 2 ? 54 : 108;
      ctx.shoeRound = roundKey;
    }
    if (cards.length !== ctx.shoe) fail(ctx, `card count ${cards.length} != shoe ${ctx.shoe}`);
    if (game.closedDeckRemaining !== (deck.hiddenCards || []).length) fail(ctx, 'closedDeckRemaining out of sync');
  }
  if (game.status === 'IN_PROGRESS') {
    const cur = game.players.find(p => p.uid === game.currentTurnPlayerId);
    if (!cur || cur.status !== 'ACTIVE') fail(ctx, `current player not ACTIVE (${cur?.status})`);
    for (const p of game.players) {
      const n = (hands[p.uid]?.cards || []).length;
      if (p.status === 'ACTIVE') {
        const want = cur && p.uid === cur.uid && game.phase === 'DISCARD_PHASE' ? 14 : 13;
        if (n !== want) fail(ctx, `${p.uid.slice(0, 6)} holds ${n}, expected ${want} (${game.phase})`);
      }
      if (p.cardCount !== n && p.status === 'ACTIVE') fail(ctx, `cardCount ${p.cardCount} != hand ${n}`);
    }
  }
  for (const p of game.players) if (!Number.isFinite(p.score) || p.score < 0) fail(ctx, `bad score ${p.score}`);
}

async function checkCoins(ctx, bots) {
  for (const b of bots) {
    const [u, led] = await Promise.all([db.collection('users').doc(b.uid).get(),
      db.collection('coinTransactions').where('uid', '==', b.uid).get()]);
    const coins = u.data()?.coins;
    if (!(coins >= 0)) fail(ctx, `negative/invalid balance ${coins}`);
    const rows = led.docs.map(d => d.data()).sort((a, b2) => String(a.createdAt).localeCompare(String(b2.createdAt)));
    const sum = rows.reduce((s, r) => s + r.amount, 0);
    if (sum !== coins) fail(ctx, `ledger sum ${sum} != balance ${coins} for ${b.name}`);
    const forGame = rows.filter(r => r.referenceId === ctx.gameId || r.referenceId === ctx.tableId);
    const count = t => forGame.filter(r => r.type === t).length;
    if (count('GAME_WIN_PRIZE') > 1) fail(ctx, `${b.name} paid the prize ${count('GAME_WIN_PRIZE')} times`);
    if (count('GAME_REFUND') > 1) fail(ctx, `${b.name} refunded ${count('GAME_REFUND')} times`);
    if (count('GAME_WIN_PRIZE') && count('GAME_REFUND')) fail(ctx, `${b.name} got both prize and refund`);
    if (count('TABLE_ENTRY_FEE') > 1) fail(ctx, `${b.name} charged entry ${count('TABLE_ENTRY_FEE')} times`);
  }
}

// ---------- strategy (same heuristics as the engine simulator) ----------
const rankIdx = r => R.RANKS.indexOf(r);
function keepScore(card, hand, jk) {
  if (R.isJoker(card, jk)) return 1000;
  let s = 0;
  for (const o of hand) {
    if (o === card || o.isPrintedJoker) continue;
    if (o.rank === card.rank) s += 3;
    if (o.suit === card.suit) { const d = Math.abs(rankIdx(o.rank) - rankIdx(card.rank)); if (d === 1) s += 4; else if (d === 2) s += 2; }
  }
  return s * 10 - R.getCardDeadwoodValue(card, jk);
}
function melds(cards, jk) {
  const out = [];
  for (let mask = 1; mask < (1 << cards.length); mask++) {
    let bits = 0; for (let x = mask; x; x &= x - 1) bits++;
    if (bits < 3) continue;
    const g = cards.filter((_, i) => mask & (1 << i));
    let type = -1;
    if (R.validatePureSequence(g, jk).isValid) type = 2;
    else if (R.validateImpureSequence(g, jk).isValid) type = 1;
    else if (R.validateSet(g, jk).isValid) type = 0;
    if (type >= 0) out.push({ mask, type });
  }
  return out;
}
function findDeclaration(ids, jk) {
  const cards = ids.map(R.cardFromInt);
  const all = melds(cards, jk);
  const full = (1 << cards.length) - 1;
  const memo = new Map();
  const dfs = (used, pure, seqs) => {
    if (used === full) return pure && seqs >= 2 ? [] : null;
    const key = used * 8 + (pure ? 4 : 0) + Math.min(seqs, 2);
    if (memo.has(key)) return memo.get(key);
    let first = 0; while (used & (1 << first)) first++;
    let res = null;
    for (const m of all) {
      if (!(m.mask & (1 << first)) || (m.mask & used)) continue;
      const rest = dfs(used | m.mask, pure || m.type === 2, seqs + (m.type > 0 ? 1 : 0));
      if (rest) { res = [m.mask, ...rest]; break; }
    }
    memo.set(key, res); return res;
  };
  const masks = dfs(0, false, 0);
  return masks && masks.map(mask => ids.filter((_, i) => mask & (1 << i)));
}
function greedyGroups(ids, jk) {
  const cards = ids.map(R.cardFromInt);
  const all = melds(cards, jk).sort((a, b) => (b.type === 2) - (a.type === 2));
  let used = 0; const groups = [];
  for (const m of all) { if (m.mask & used) continue; used |= m.mask; groups.push(ids.filter((_, i) => m.mask & (1 << i))); }
  const rest = ids.filter((_, i) => !(used & (1 << i)));
  if (rest.length) groups.push(rest);
  return groups;
}
const jokerFor = (s, uid) => (s.game.jokerMode !== 'CLOSED' || (s.game.openedJokerPlayerUids || []).includes(uid))
  ? R.cardFromInt(s.deck.joker) : null;

// ---------- one match ----------
async function playMatch(cfg, users) {
  const label = `${cfg.players}p ${cfg.mode} ${cfg.joker} t${cfg.timer} ${cfg.entry}${cfg.chaos ? ' ' + cfg.chaos : ''}`;
  const ctx = { label, shoe: cfg.players <= 2 ? 54 : 108 };
  stats.matches++;
  const bots = users.slice(0, cfg.players);
  const host = bots[0];
  const created = await call('createTable', host.token, { maxPlayers: cfg.players, turnTimerSeconds: cfg.timer,
    gameMode: cfg.mode, entryType: cfg.entry, entryCoins: cfg.entry === 'COIN' ? 100 : 0, jokerMode: cfg.joker,
    actionId: newActionId() });
  ctx.tableId = created.tableId;
  // Concurrent joins, some sent twice (double tap).
  await Promise.all(bots.slice(1).flatMap(b => {
    const j = () => tryCall('joinTable', b.token, { roomCode: created.roomCode });
    return rand() < 0.3 ? (stats.dupTaps++, [j(), j()]) : [j()];
  }));
  // Double-tapped start.
  const starts = await Promise.all([1, 2].map(() => tryCall('startGame', host.token, { tableId: ctx.tableId })));
  const gameId = starts.find(s => s.gameId)?.gameId;
  if (!gameId) return fail(ctx, 'start failed', { starts });
  if (starts.every(s => s.gameId) && starts[0].gameId !== starts[1].gameId) fail(ctx, 'double start created two games');
  ctx.gameId = gameId;
  const byUid = Object.fromEntries(bots.map(b => [b.uid, b]));
  let lastRound = 0; let guard = 0; let stuckSince = Date.now(); let lastSig = '';
  const removed = new Set();

  while (guard++ < 4000) {
    const s = await readState(gameId, bots);
    ctx.game = s.game;
    checkInvariants(ctx, s);
    const g = s.game;
    const sig = `${g.status}|${g.currentRound}|${g.turnNumber}|${g.phase}|${(g.finalResults || []).length}`;
    if (sig !== lastSig) { lastSig = sig; stuckSince = Date.now(); }
    // Deadlock detector: nothing may stay frozen longer than timer + grace + declaration window.
    const limit = 1000 * ((cfg.timer || 0) + 45) + 20000;
    if (Date.now() - stuckSince > limit) { fail(ctx, `no progress for ${Math.round((Date.now() - stuckSince) / 1000)}s at ${sig}`); break; }
    if (g.currentRound !== lastRound) { lastRound = g.currentRound; stats.rounds++; }
    if (g.status === 'COMPLETED') { stats.completed++; break; }

    // Tick storm: every seated client asks the server to advance timers at once.
    if (rand() < 0.15) {
      stats.tickStorms++;
      await Promise.all(bots.map(b => tryCall('gameAction', b.token, game$(b.uid, gameId, 'tick'))));
    }

    if (g.status === 'ROUND_OVER') {
      if (rand() < 0.6) await Promise.all([1, 2].map(() =>
        tryCall('gameAction', host.token, game$(host.uid, gameId, 'nextRound', { expectedRound: g.currentRound }))));
      else await sleep(1500);
      continue;
    }
    if (g.status === 'DECLARING') {
      const pending = g.players.filter(p => p.status === 'ACTIVE' && p.uid !== g.declaringPlayerId &&
        !(g.submittedPlayerUids || []).includes(p.uid));
      const skip = cfg.chaos === 'missing-submit' && rand() < 0.5;
      if (skip) { stats.missedSubmits++; await sleep(4000); continue; }
      await Promise.all(pending.map(p => {
        const ids = s.hands[p.uid].cards;
        const groups = greedyGroups(ids, jokerFor(s, p.uid));
        stats.submits++;
        const send = () => tryCall('gameAction', byUid[p.uid].token, game$(p.uid, gameId, 'submitFinalHand', { groups }));
        return rand() < 0.2 ? Promise.all([send(), send()]) : send();
      }));
      continue;
    }
    if (g.status !== 'IN_PROGRESS') { await sleep(500); continue; }

    const uid = g.currentTurnPlayerId;
    const bot = byUid[uid];
    const hand = s.hands[uid].cards;
    const jk = jokerFor(s, uid);

    // Host removes a non-host player once in removal matches.
    if (cfg.chaos === 'host-remove' && !removed.size && g.turnNumber > 4) {
      const victim = g.players.find(p => !p.isHost && p.status === 'ACTIVE');
      if (victim) {
        removed.add(victim.uid); stats.removals++;
        await tryCall('gameAction', host.token, game$(host.uid, gameId, 'removePlayerByHost', { targetUid: victim.uid }));
        continue;
      }
    }
    // An idle player: let the server timer take the turn.
    if (cfg.chaos === 'idle' && cfg.timer && uid !== host.uid && g.phase === 'DRAW_PHASE' && rand() < 0.5) {
      stats.idleTimeouts++;
      await sleep((cfg.timer + 6) * 1000);
      // Like the real app: once the deadline passes, the other seated clients ask the server to tick.
      await tryCall('gameAction', host.token, game$(host.uid, gameId, 'tick'));
      continue;
    }

    if (g.phase === 'DRAW_PHASE') {
      if (g.jokerMode === 'CLOSED' && !(g.openedJokerPlayerUids || []).includes(uid) && rand() < 0.3) {
        await tryCall('gameAction', bot.token, game$(uid, gameId, 'openClosedJoker'));
      }
      if (rand() < 0.04 && g.turnNumber > 0) {
        stats.drops++;
        await tryCall('gameAction', bot.token, game$(uid, gameId, 'dropGame', { expectedRound: g.currentRound }));
        continue;
      }
      const action = rand() < 0.3 && g.openPile.length ? 'drawFromOpen' : 'drawFromClosed';
      const input = { expectedRound: g.currentRound, expectedTurnNumber: g.turnNumber };
      const r = rand();
      if (r < 0.15) { // double tap: two separate requests
        stats.dupTaps++;
        const res = await Promise.all([1, 2].map(() => tryCall('gameAction', bot.token, game$(uid, gameId, action, input))));
        if (res.filter(x => !x.rejected).length > 1) {
          const after = await readState(gameId, bots);
          if ((after.hands[uid].cards || []).length > 14) fail(ctx, 'double tap drew two cards');
        }
      } else if (r < 0.25) { // network retry: same actionId twice
        stats.retries++;
        const id = newActionId();
        await Promise.all([1, 2].map(() => tryCall('gameAction', bot.token, game$(uid, gameId, action, input, id))));
      } else {
        await tryCall('gameAction', bot.token, game$(uid, gameId, action, input));
      }
      continue;
    }

    // DISCARD_PHASE (14 cards)
    if (hand.length !== 14) { await sleep(200); continue; }
    const cards = hand.map(R.cardFromInt);
    const loose = cards.filter(c => keepScore(c, cards, jk) < 20).length;
    if (loose <= 2) {
      for (const discard of hand) {
        if (discard === g.cardDrawnFromOpenThisTurn) continue;
        const rest = hand.filter(x => x !== discard);
        const jk2 = R.hasPureSequenceInHand(rest.map(R.cardFromInt)) ? R.cardFromInt(s.deck.joker) : jk;
        const groups = findDeclaration(rest, jk2);
        if (groups) {
          stats.declares++;
          await tryCall('gameAction', bot.token, game$(uid, gameId, 'declareGame', { card: discard, groups }));
          break;
        }
      }
      const again = (await db.collection('games').doc(gameId).get()).data();
      if (again.status !== 'IN_PROGRESS' || again.turnNumber !== g.turnNumber) continue;
    }
    if (rand() < 0.015) { // wrong show
      stats.wrongShows++;
      const discard = hand.find(x => x !== g.cardDrawnFromOpenThisTurn);
      await tryCall('gameAction', bot.token, game$(uid, gameId, 'declareGame',
        { card: discard, groups: [hand.filter(x => x !== discard)] }));
      continue;
    }
    let best = null;
    for (const id of hand) {
      if (id === g.cardDrawnFromOpenThisTurn) continue;
      const sc = keepScore(R.cardFromInt(id), cards, jk);
      if (!best || sc < best.sc) best = { id, sc };
    }
    const input = { card: best.id, expectedRound: g.currentRound, expectedTurnNumber: g.turnNumber };
    if (rand() < 0.15) { // double tap discard
      stats.dupTaps++;
      await Promise.all([1, 2].map(() => tryCall('gameAction', bot.token, game$(uid, gameId, 'discardCard', input))));
    } else {
      await tryCall('gameAction', bot.token, game$(uid, gameId, 'discardCard', input));
    }
  }
  if (guard >= 4000) fail(ctx, 'match did not finish within 4000 steps');
  await sleep(300);
  await checkCoins(ctx, bots);
  const t = (await db.collection('tables').doc(ctx.tableId).get()).data();
  if (t?.activeGameId === gameId) fail(ctx, 'table still points at the completed game');
}

// ---------- matrix ----------
(async () => {
  const t0 = Date.now();
  console.log('Creating 6 bot accounts on the Auth emulator…');
  const users = [];
  for (let i = 1; i <= 6; i++) users.push(await makeUser(i));
  const configs = [];
  for (const players of [2, 3, 4, 5, 6]) {
    for (const mode of ['Points Rummy', 'Pool 101', 'Pool 201', 'Best of 2 Deals']) {
      for (const joker of ['OPEN', 'CLOSED']) {
        configs.push({ players, mode, joker, timer: 30, entry: (players + mode.length) % 2 ? 'COIN' : 'FREE' });
      }
    }
  }
  // Focused chaos matches.
  configs.push({ players: 3, mode: 'Points Rummy', joker: 'OPEN', timer: 15, entry: 'FREE', chaos: 'idle' });
  configs.push({ players: 4, mode: 'Pool 101', joker: 'CLOSED', timer: 15, entry: 'COIN', chaos: 'host-remove' });
  configs.push({ players: 2, mode: 'Points Rummy', joker: 'OPEN', timer: 30, entry: 'COIN', chaos: 'host-remove' });
  configs.push({ players: 3, mode: 'Best of 2 Deals', joker: 'OPEN', timer: 30, entry: 'FREE', chaos: 'missing-submit' });
  const run = configs.filter(c => !filter || JSON.stringify(c).includes(filter));
  for (const cfg of run) {
    for (let k = 0; k < perConfig; k++) {
      const before = stats.failures.length;
      const ts = Date.now();
      try { await playMatch(cfg, users); } catch (e) {
        stats.failures.push({ config: JSON.stringify(cfg), message: `crash: ${e.message}` });
        console.log('  CRASH', e.message);
      }
      console.log(`${stats.failures.length > before ? 'FAIL' : 'ok  '} ${cfg.players}p ${cfg.mode.padEnd(15)} ${cfg.joker.padEnd(6)} t${cfg.timer} ${cfg.entry.padEnd(4)} ${cfg.chaos || ''} (${((Date.now() - ts) / 1000).toFixed(0)}s)`);
    }
  }
  const { failures, ...counts } = stats;
  console.log('\nSUMMARY', JSON.stringify(counts));
  console.log(`failures: ${failures.length}  time: ${((Date.now() - t0) / 60000).toFixed(1)} min`);
  require('node:fs').writeFileSync(process.env.LIVE_REPORT || 'live_report.json', JSON.stringify(stats, null, 2));
  process.exit(failures.length ? 1 : 0);
})();
