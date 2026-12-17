const { randomBytes, randomInt, scryptSync, timingSafeEqual } = require('node:crypto');
const { FieldValue } = require('firebase-admin/firestore');
const { cardFromInt } = require('./engine/rummyRules');
const { GameError, requireState, newDeal, wakeAt, cardId, tick, play } = require('./engine/multiplayer');
const { walletEntry, recordMatch } = require('./economy');

const codeChars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const modes = ['Points Rummy', 'Pool 101', 'Pool 201', 'Best of 2 Deals'];
const timers = [0, 15, 30, 45, 60];
const iso = ms => new Date(ms).toISOString();
const isGuest = auth => auth.token.firebase?.sign_in_provider === 'anonymous';

function string(value, max, fallback = '') {
  return typeof value === 'string' ? value.trim().slice(0, max) : fallback;
}

function integer(value, fallback, min, max) {
  const parsed = Number(value ?? fallback);
  requireState(Number.isSafeInteger(parsed) && parsed >= min && parsed <= max, 'Invalid table settings.', 'invalid-argument');
  return parsed;
}

function passcodeHash(password, salt) {
  return scryptSync(password, salt, 32).toString('hex');
}

function checkedId(value, label) {
  requireState(typeof value === 'string' && /^[\w-]{1,128}$/.test(value), `Invalid ${label}.`, 'invalid-argument');
  return value;
}

function createMultiplayer(functions, db) {
  const tables = db.collection('tables');
  const games = db.collection('games');
  const users = db.collection('users');
  const codes = db.collection('roomCodes');

  function callable(handler) {
    return functions.https.onCall(async (input, context) => {
      if (!context.auth) throw new functions.https.HttpsError('unauthenticated', 'Sign in to play.');
      try {
        return await handler(input || {}, context.auth);
      } catch (error) {
        if (error instanceof GameError) throw new functions.https.HttpsError(error.code, error.message);
        throw error;
      }
    });
  }

  function profileAllowsPlay(profile, auth) {
    requireState(!['SUSPENDED', 'BLOCKED', 'DELETING'].includes(profile?.accountStatus), 'This account cannot join a match.', 'permission-denied');
    return profile?.isGuest === true || isGuest(auth);
  }

  function player(auth, data, profile, seatIndex, isHost) {
    return {
      uid: auth.uid, seatIndex, isHost, connected: true, cardCount: 13, score: 0, status: 'ACTIVE',
      displayName: string(profile?.displayName || auth.token.name || data.displayName, 60) || 'Player',
      photoURL: string(profile?.photoURL || auth.token.picture || data.photoURL, 2048),
    };
  }

  function walletChange(tx, snap, amount, id, type, gameOrTableId, now) {
    requireState(snap.exists, 'A registered wallet is required.');
    const profile = snap.data();
    const balanceAfter = walletEntry(db, tx, snap.id, profile, amount, id, type, gameOrTableId, now);
    tx.update(snap.ref, {
      coins: balanceAfter,
      lifetimeCoinsEarned: profile.lifetimeCoinsEarned,
      lifetimeCoinsSpent: profile.lifetimeCoinsSpent,
      updatedAt: iso(now),
    });
    return balanceAfter;
  }

  function migrateLobbyCredential(tx, ref, table) {
    if (typeof table.passwordHash !== 'string' || !table.passwordHash) return;
    const salt = randomBytes(16).toString('hex');
    tx.set(ref.collection('private').doc('join'), { salt, hash: passcodeHash(table.passwordHash, salt) });
    tx.update(ref, { passwordHash: FieldValue.delete() });
  }

  async function createTable(data, auth) {
    const maxPlayers = integer(data.maxPlayers, 2, 2, 6);
    const turnTimerSeconds = integer(data.turnTimerSeconds, 30, 0, 60);
    const gameMode = data.gameMode || modes[0];
    requireState(modes.includes(gameMode) && timers.includes(turnTimerSeconds), 'Unsupported game mode or timer.', 'invalid-argument');
    const entryType = data.entryType === 'COIN' ? 'COIN' : 'FREE';
    const entryCoins = entryType === 'COIN' ? integer(data.entryCoins, 0, 100, 1000000) : 0;
    const creationFee = entryCoins ? 50 : 0;
    const password = string(data.password, 128);
    const salt = password ? randomBytes(16).toString('hex') : null;
    const credential = salt ? { salt, hash: passcodeHash(password, salt) } : null;
    const request = data.actionId ? checkedId(data.actionId, 'action ID') : null;
    const receipt = request ? users.doc(auth.uid).collection('requests').doc(`table_${request}`) : null;
    const tableRef = tables.doc();
    for (let attempt = 0; attempt < 10; attempt++) {
      const roomCode = Array.from({ length: 6 }, () => codeChars[randomInt(codeChars.length)]).join('');
      const codeRef = codes.doc(roomCode);
      const reply = await db.runTransaction(async tx => {
        if (receipt) {
          const previous = await tx.get(receipt);
          if (previous.exists) return previous.data();
        }
        const [code, profile] = await tx.getAll(codeRef, users.doc(auth.uid));
        if (code.exists || !(await tx.get(tables.where('roomCode', '==', roomCode).limit(1))).empty) return null;
        const guest = profileAllowsPlay(profile.data(), auth);
        requireState(!entryCoins || !guest, 'Guest accounts cannot enter coin tables.', 'permission-denied');
        const host = player(auth, data, profile.data(), 0, true);
        const now = Date.now();
        const table = {
          tableId: tableRef.id, roomCode, tableName: string(data.tableName, 60) || `${host.displayName}'s Table`,
          hostUid: auth.uid, maxPlayers, playerCount: 1, status: 'WAITING', players: [host],
          gameType: '13_CARD_RUMMY', gameMode, turnTimerSeconds, entryType, entryCoins, creationFee,
          prizePool: entryCoins, hasPassword: Boolean(credential), activeGameId: null,
          creationPayerUid: auth.uid,
          jokerMode: data.jokerMode === 'CLOSED' ? 'CLOSED' : 'OPEN',
          firstDropPenalty: integer(data.firstDropPenalty, 20, 0, 999),
          middleDropPenalty: integer(data.middleDropPenalty, 40, 0, 999),
          maxPenalty: integer(data.maxPenalty, 80, 1, 999), createdAt: iso(now), updatedAt: iso(now),
        };
        if (entryCoins) {
          requireState(profile.exists, 'A registered wallet is required.');
          const wallet = profile.data();
          walletEntry(db, tx, auth.uid, wallet, -creationFee, `create_${tableRef.id}`, 'TABLE_CREATION_FEE', tableRef.id, now);
          walletEntry(db, tx, auth.uid, wallet, -entryCoins, `host_${tableRef.id}`, 'TABLE_ENTRY_FEE', tableRef.id, now);
          tx.set(profile.ref, { ...wallet, updatedAt: iso(now) });
        }
        tx.create(tableRef, table);
        tx.create(tableRef.collection('players').doc(auth.uid), host);
        tx.create(codeRef, { tableId: tableRef.id });
        if (credential) tx.create(tableRef.collection('private').doc('join'), credential);
        const result = { tableId: tableRef.id, roomCode };
        if (receipt) tx.create(receipt, result);
        return result;
      });
      if (reply) return reply;
    }
    throw new GameError('resource-exhausted', 'Could not reserve a room code.');
  }

  async function joinTable(data, auth) {
    const roomCode = string(data.roomCode, 12).toUpperCase();
    requireState(/^[A-Z0-9]{4,12}$/.test(roomCode), 'Enter a room code.', 'invalid-argument');
    return db.runTransaction(async tx => {
      const reserved = await tx.get(codes.doc(roomCode));
      const doc = reserved.exists ? await tx.get(tables.doc(reserved.data().tableId)) :
        (await tx.get(tables.where('roomCode', '==', roomCode).limit(1))).docs[0];
      requireState(doc?.exists, 'Room not found.', 'not-found');
      const table = doc.data();
      const profile = await tx.get(users.doc(auth.uid));
      const guest = profileAllowsPlay(profile.data(), auth);
      const reply = { tableId: doc.id, roomCode, status: table.status, activeGameId: table.activeGameId || null };
      const existing = table.players.find(entry => entry.uid === auth.uid);
      if (existing && ['WAITING', 'PLAYING'].includes(table.status)) {
        migrateLobbyCredential(tx, doc.ref, table);
        return { ...reply, seatIndex: existing.seatIndex };
      }
      requireState(table.status === 'WAITING', 'Game has already started or the room has closed.');
      requireState(table.players.length < table.maxPlayers, 'Table is full.', 'resource-exhausted');
      requireState(!table.kickedPlayerUids?.includes(auth.uid), 'You were removed from this room.', 'permission-denied');
      if (table.hasPassword) {
        const credentials = await tx.get(doc.ref.collection('private').doc('join'));
        const password = string(data.password, 128);
        const secret = credentials.data();
        const matches = secret ? timingSafeEqual(Buffer.from(passcodeHash(password, secret.salt), 'hex'), Buffer.from(secret.hash, 'hex')) :
          Boolean(table.passwordHash) && table.passwordHash === password;
        requireState(matches, 'Incorrect table password.', 'permission-denied');
      }
      const fee = table.entryType === 'COIN' ? table.entryCoins : 0;
      requireState(!fee || !guest, 'Guest accounts cannot enter coin tables.', 'permission-denied');
      const used = new Set(table.players.map(entry => entry.seatIndex));
      const seatIndex = Array.from({ length: table.maxPlayers }, (_, i) => i).find(i => !used.has(i));
      const next = player(auth, data, profile.data(), seatIndex, false);
      const now = Date.now();
      const playerRef = doc.ref.collection('players').doc(auth.uid);
      const oldSeat = await tx.get(playerRef);
      const admission = (oldSeat.data()?.admission || 0) + 1;
      migrateLobbyCredential(tx, doc.ref, table);
      if (fee) walletChange(tx, profile, -fee,
        `entry_${doc.id}_${auth.uid}_${admission}`, 'TABLE_ENTRY_FEE', doc.id, now);
      const players = [...table.players, next];
      tx.update(doc.ref, { players, playerCount: players.length, prizePool: (table.prizePool || 0) + fee, updatedAt: iso(now) });
      tx.set(playerRef, { ...next, admission });
      return { ...reply, seatIndex };
    });
  }

  async function leaveTable(data, auth, kick = false) {
    const target = kick ? checkedId(data.targetUid, 'player ID') : auth.uid;
    if (!kick && !data.lobbyOnly) {
      const current = (await tables.doc(checkedId(data.tableId, 'table ID')).get()).data();
      if (current?.status === 'PLAYING' && current.activeGameId &&
          current.players?.some(entry => entry.uid === target)) {
        const response = await gameAction({ gameId: current.activeGameId, action: 'leaveGame' }, auth);
        return { success: true, forfeited: true, status: response.status };
      }
    }
    return db.runTransaction(async tx => {
      const doc = await tx.get(tables.doc(checkedId(data.tableId, 'table ID')));
      if (!doc.exists) return { success: true };
      const table = doc.data();
      requireState(!kick || (table.hostUid === auth.uid && target !== auth.uid), 'Only the host can remove another player.', 'permission-denied');
      if (!table.players.some(entry => entry.uid === target)) return { success: true };
      if (table.status !== 'WAITING') return { success: false };
      const seat = doc.ref.collection('players').doc(target);
      const [profile, membership] = await tx.getAll(users.doc(target), seat);
      const players = table.players.filter(entry => entry.uid !== target).sort((a, b) => a.seatIndex - b.seatIndex);
      const hostUid = table.hostUid === target ? players[0]?.uid || '' : table.hostUid;
      for (const entry of players) entry.isHost = entry.uid === hostUid;
      const fee = table.entryType === 'COIN' ? table.entryCoins : 0;
      const creationRefund = players.length === 0 ? table.creationFee || 0 : 0;
      const originalHost = table.creationPayerUid || table.hostUid;
      const creationProfile = creationRefund && originalHost !== target ? await tx.get(users.doc(originalHost)) : null;
      const now = Date.now();
      const refund = fee + (originalHost === target ? creationRefund : 0);
      if (refund && profile.exists) walletChange(tx, profile, refund,
        `refund_${doc.id}_${target}_${membership.data()?.admission || 0}`, 'GAME_REFUND', doc.id, now);
      if (creationProfile?.exists) walletChange(tx, creationProfile, creationRefund,
        `creation_refund_${doc.id}`, 'GAME_REFUND', doc.id, now);
      tx.update(doc.ref, {
        players, hostUid, playerCount: players.length, status: players.length ? 'WAITING' : 'ABANDONED',
        prizePool: Math.max(0, (table.prizePool || 0) - fee), updatedAt: iso(now),
        kickedPlayerUids: kick ? [...new Set([...(table.kickedPlayerUids || []), target])] : (table.kickedPlayerUids || []),
      });
      tx.set(seat, { seated: false }, { merge: true });
      if (hostUid && hostUid !== table.hostUid) {
        tx.set(doc.ref.collection('players').doc(hostUid), { isHost: true }, { merge: true });
      }
      return { success: true };
    });
  }

  const LOBBY_STALE_MS = 5 * 60 * 1000;
  // When the next lobby sweep should look at this table: 5 minutes after the oldest
  // presence ping. Players on old app versions never ping and are never swept.
  function presenceCheckAt(players) {
    const seen = players.map(entry => Date.parse(entry.lastSeenAt)).filter(Number.isFinite);
    return seen.length ? iso(Math.min(...seen) + LOBBY_STALE_MS) : null;
  }

  async function lobbyPresence(data, auth) {
    const ref = tables.doc(checkedId(data.tableId, 'table ID'));
    return db.runTransaction(async tx => {
      const doc = await tx.get(ref);
      const table = doc.data();
      if (!doc.exists || table.status !== 'WAITING') return { ok: true, status: table?.status || 'MISSING' };
      const players = table.players.map(entry => entry.uid === auth.uid ? { ...entry, lastSeenAt: iso(Date.now()) } : entry);
      if (!players.some(entry => entry.uid === auth.uid)) return { ok: false, status: 'NOT_SEATED' };
      tx.update(ref, { players, presenceCheckAt: presenceCheckAt(players) });
      return { ok: true, status: 'WAITING' };
    });
  }

  async function sweepStaleLobbies(now) {
    const due = await tables.where('status', '==', 'WAITING').where('presenceCheckAt', '<=', iso(now)).limit(25).get();
    for (const doc of due.docs) {
      const stale = (doc.data().players || []).filter(entry => now - Date.parse(entry.lastSeenAt) > LOBBY_STALE_MS);
      for (const entry of stale) {
        try {
          await leaveTable({ tableId: doc.id, lobbyOnly: true }, { uid: entry.uid });
        } catch (error) {
          console.error('Lobby sweep failed', doc.id, entry.uid, error);
        }
      }
      await db.runTransaction(async tx => {
        const fresh = await tx.get(doc.ref);
        if (fresh.exists && fresh.data().status === 'WAITING') {
          tx.update(doc.ref, { presenceCheckAt: presenceCheckAt(fresh.data().players || []) });
        }
      }).catch(error => console.error('Lobby sweep update failed', doc.id, error));
    }
  }

  function writeGame(tx, ref, game, deck, hands, changed, now, writeDeck = true, previousSeq = 0) {
    game.schemaVersion = 2;
    game.updatedAt = iso(now);
    const nextWakeAt = wakeAt(game);
    if (nextWakeAt == null) delete game.nextWakeAt;
    else game.nextWakeAt = nextWakeAt;
    for (const uid of changed) {
      const player = game.players.find(entry => entry.uid === uid);
      player.handVersion = (player.handVersion || 0) + 1;
      hands[uid].round = game.currentRound;
      hands[uid].version = player.handVersion;
      tx.set(ref.collection('privateHands').doc(uid), hands[uid]);
    }
    tx.set(ref, game);
    if (writeDeck) tx.set(ref.collection('serverState').doc('deck'), deck);
    for (const entry of game.actionLog || []) {
      if (entry.seq > previousSeq) tx.set(ref.collection('actions').doc(String(entry.seq)), entry);
    }
  }

  async function startGame(data, auth) {
    const ref = games.doc();
    return db.runTransaction(async tx => {
      const tableRef = tables.doc(checkedId(data.tableId, 'table ID'));
      const [doc, profile] = await tx.getAll(tableRef, users.doc(auth.uid));
      requireState(doc.exists, 'Table not found.', 'not-found');
      profileAllowsPlay(profile.data(), auth);
      const table = doc.data();
      requireState(table.hostUid === auth.uid, 'Only the host can start.', 'permission-denied');
      if (table.status === 'PLAYING' && table.activeGameId) return { gameId: table.activeGameId };
      requireState(table.status === 'WAITING', 'This table is not waiting.');
      requireState(table.players.length >= 2 && table.players.length <= 6 &&
        new Set(table.players.map(entry => entry.uid)).size === table.players.length &&
        new Set(table.players.map(entry => entry.seatIndex)).size === table.players.length, 'Two to six distinct seated players are required.');
      const now = Date.now();
      const game = {
        gameId: ref.id, tableId: doc.id, tableName: table.tableName, roomCode: table.roomCode,
        gameMode: table.gameMode || modes[0], turnTimerSeconds: table.turnTimerSeconds ?? 30,
        firstDropPenalty: table.firstDropPenalty ?? 20, middleDropPenalty: table.middleDropPenalty ?? 40,
        maxPenalty: table.maxPenalty ?? 80, jokerMode: table.jokerMode || 'OPEN',
        entryType: table.entryType || 'FREE', entryCoins: table.entryCoins || 0, prizePool: table.prizePool || 0,
        creationFee: table.creationFee || 0, createdAt: iso(now), startedAt: iso(now),
        playerCount: table.players.length, playerUids: table.players.map(entry => entry.uid),
        players: table.players.map(entry => ({ ...entry, isHost: entry.uid === auth.uid })),
        actionLog: [], roundHistory: [],
      };
      const hands = Object.create(null);
      const deck = {};
      const changed = newDeal(game, hands, deck, now, true);
      writeGame(tx, ref, game, deck, hands, changed, now);
      migrateLobbyCredential(tx, tableRef, table);
      tx.update(tableRef, { status: 'PLAYING', activeGameId: ref.id, updatedAt: iso(now) });
      return { gameId: ref.id };
    });
  }

  function migrate(game, deck, hands, table, now) {
    game.jokerMode = table?.jokerMode || game.jokerMode || 'OPEN';
    game.entryType = table?.entryType || game.entryType || 'FREE';
    game.prizePool = table?.prizePool ?? game.prizePool ?? 0;
    deck.joker = cardId(deck.joker ?? game.openJoker);
    deck.hiddenCards = (deck.hiddenCards ?? game.closedDeck ?? []).map(cardId);
    game.openPile = (game.openPile || []).map(cardId);
    game.openJoker = game.jokerMode === 'CLOSED' ? null : deck.joker;
    if (game.jokerMode === 'CLOSED') {
      game.effectiveWildRank = null;
      game.actionLog = (game.actionLog || []).map(entry => {
        if (entry.type !== 'CLOSED_JOKER_OPENED') return entry;
        const { card, ...safe } = entry;
        return { ...safe, description: 'A player unlocked the Closed Joker.' };
      });
    }
    delete game.closedDeck;
    if (game.cardDrawnFromOpenThisTurn != null) game.cardDrawnFromOpenThisTurn = cardId(game.cardDrawnFromOpenThisTurn);
    game.playerUids = game.players.map(player => player.uid);
    game.openedJokerPlayerUids ??= [];
    for (const player of game.players) {
      player.status ||= 'ACTIVE';
      player.isHost = table ? table.hostUid === player.uid : player.isHost === true;
      player.lastHeartbeat = iso(now);
      if (game.jokerMode === 'CLOSED' && game.openedJokerPlayerUids.includes(player.uid)) hands[player.uid].revealedJoker = deck.joker;
    }
  }

  async function gameAction(data, auth, scheduled = false) {
    const ref = games.doc(checkedId(data.gameId, 'game ID'));
    const kind = data.action;
    const uid = auth?.uid;
    const receipt = uid && data.actionId ? ref.collection('receipts').doc(`${uid}_${checkedId(data.actionId, 'action ID')}`) : null;
    if (!scheduled && kind === 'tick') {
      // Every client ticks once a deadline passes; most of those calls have nothing to do.
      const peek = (await ref.get()).data();
      requireState(peek, 'Game not found.', 'not-found');
      requireState(peek.players.some(player => player.uid === uid), 'You are not seated at this game.', 'permission-denied');
      const idle = peek.schemaVersion === 2 && (peek.status === 'COMPLETED' ||
        (peek.nextWakeAt != null && Date.parse(peek.nextWakeAt) > Date.now()));
      if (idle) return { success: true, status: peek.status, isGameOver: peek.status === 'COMPLETED', serverNow: Date.now() };
    }
    return db.runTransaction(async tx => {
      const doc = await tx.get(ref);
      requireState(doc.exists, 'Game not found.', 'not-found');
      const game = doc.data();
      requireState(scheduled || game.players.some(player => player.uid === uid), 'You are not seated at this game.', 'permission-denied');
      if (receipt) {
        const replay = await tx.get(receipt);
        if (replay.exists) return { ...replay.data(), serverNow: Date.now() };
      }
      const legacy = game.schemaVersion !== 2;
      const previousSeq = game.actionLog?.at(-1)?.seq || 0;
      const now = Date.now();
      if (!legacy && kind === 'sync') return { status: game.status, serverNow: now };
      if (!legacy && (kind === 'heartbeat' || kind === 'disconnect') && game.status === 'COMPLETED') {
        return { status: game.status, serverNow: now };
      }
      if (!scheduled && !['sync', 'tick', 'heartbeat', 'disconnect', 'leaveGame'].includes(kind)) {
        profileAllowsPlay((await tx.get(users.doc(uid))).data(), auth);
      }
      game.currentRound ??= 1;
      game.turnNumber ??= 0;
      game.openedJokerPlayerUids ??= [];
      game.finalResults ??= [];
      game.submittedPlayerUids ??= [];
      game.maxPenalty ??= 80;
      game.firstDropPenalty ??= 20;
      game.middleDropPenalty ??= 40;
      const tableRef = tables.doc(game.tableId);
      const deckRef = ref.collection('serverState').doc('deck');
      const handRefs = game.players.map(player => ref.collection('privateHands').doc(player.uid));
      const presenceOnly = !legacy && ['heartbeat', 'disconnect'].includes(kind) &&
        now - Date.parse(game.players.find(player => player.uid === uid)?.lastHeartbeat) < 180000;
      const [deckDoc, tableDoc, ...handDocs] = presenceOnly ? [] : await tx.getAll(deckRef, tableRef, ...handRefs);
      const deck = deckDoc?.data() || {};
      const hands = Object.fromEntries(handDocs.map(hand => [hand.id, {
        ...hand.data(), cards: (hand.data()?.cards || []).map(cardId),
      }]));
      if (legacy) migrate(game, deck, hands, tableDoc?.data(), now);
      const before = game.status;
      const effect = kind === 'sync' ? null : scheduled ? { changed: tick(game, deck, hands, now) } :
        play(game, deck, hands, uid, kind, data, now);
      const completed = before !== 'COMPLETED' && game.status === 'COMPLETED';
      if (completed) {
        const profileDocs = await tx.getAll(...game.players.map(player => users.doc(player.uid)));
        const table = tableDoc?.data();
        if ((effect?.cancelled || !game.winnerPlayerId) && table?.entryType === 'COIN') {
          // A cancelled coin match returns every entry fee, and the host's
          // creation fee too (one ledger entry per player, so one write each).
          const payer = table.creationPayerUid || table.hostUid;
          for (const profile of profileDocs) {
            const amount = (table.entryCoins || 0) + (profile.id === payer ? table.creationFee || 0 : 0);
            if (profile.exists && amount > 0) walletChange(tx, profile, amount,
              `cancel_${ref.id}_${profile.id}`, 'GAME_REFUND', ref.id, now);
          }
        } else if (!effect?.cancelled) {
          const profiles = profileDocs.filter(profile => profile.exists);
          const saved = await Promise.all(profiles.map(profile => tx.get(profile.ref.collection('achievements'))));
          for (const [index, profile] of profiles.entries()) {
            const tally = profile.data();
            const won = profile.id === game.winnerPlayerId;
            if (won && game.entryType === 'COIN' && game.prizePool > 0) {
              walletEntry(db, tx, profile.id, tally, game.prizePool, `payout_${ref.id}`, 'GAME_WIN_PRIZE', ref.id, now);
            }
            recordMatch(db, tx, profile.ref, tally,
              new Map(saved[index].docs.map(doc => [doc.id, doc.data()])), game, now);
            tx.set(profile.ref, { ...tally, updatedAt: iso(now) });
          }
        }
        if (tableDoc?.exists && table.activeGameId === ref.id) {
          const status = effect?.cancelled && table.entryType !== 'COIN' ? 'WAITING' : 'FINISHED';
          // Presence stamps from before the game must not get the reopened lobby swept at once.
          const players = (table.players || []).map(({ lastSeenAt, ...entry }) => entry);
          tx.update(tableRef, { status, activeGameId: null, updatedAt: iso(now), players, presenceCheckAt: null });
        }
      }
      if (scheduled && !legacy && effect?.changed == null && game.nextWakeAt && Date.parse(game.nextWakeAt) <= now) {
        const next = wakeAt(game);
        tx.update(ref, { nextWakeAt: next == null || Date.parse(next) <= now ? FieldValue.delete() : next });
      }
      if (legacy || effect?.changed != null) {
        const changed = new Set([...(legacy ? game.playerUids : []), ...(effect?.changed || [])]);
        writeGame(tx, ref, game, deck, hands, changed, now, !presenceOnly, previousSeq);
      }
      const response = { success: true, status: game.status, isGameOver: game.status === 'COMPLETED',
        ...effect?.response };
      if (receipt) tx.create(receipt, response);
      return { ...response, serverNow: Date.now() };
    });
  }

  const handlers = {
    createTable: callable(createTable), joinTable: callable(joinTable), startGame: callable(startGame),
    leaveTable: callable(leaveTable), kickPlayerFromTable: callable((data, auth) => leaveTable(data, auth, true)),
    gameAction: callable(gameAction),
    updatePresence: callable(async (data, auth) => {
      if (data.gameId) return gameAction({ ...data, action: data.connected === false ? 'disconnect' : 'heartbeat' }, auth);
      if (data.tableId) return lobbyPresence(data, auth);
      return { ok: true };
    }),
  };
  for (const action of ['drawFromClosed', 'drawFromOpen', 'discardCard', 'dropGame', 'declareGame']) {
    handlers[action] = callable(async (data, auth) => {
      const response = await gameAction({ ...data, action }, auth);
      if (response.drawnCard != null) response.drawnCard = cardFromInt(response.drawnCard);
      return response;
    });
  }
  handlers.advanceExpiredGames = functions.pubsub.schedule('every 1 minutes').onRun(async () => {
    const due = await games.where('nextWakeAt', '<=', iso(Date.now())).orderBy('nextWakeAt').limit(200).get();
    const outcomes = await Promise.allSettled(due.docs.map(doc => gameAction({ gameId: doc.id, action: 'tick' }, null, true)));
    await Promise.all(outcomes.map(async (outcome, index) => {
      if (outcome.status !== 'rejected') return;
      console.error('Game deadline update failed', due.docs[index].id, outcome.reason);
      // Push a failing game back so it cannot block the head of the queue every minute.
      const seen = due.docs[index].data().nextWakeAt;
      await db.runTransaction(async tx => {
        const fresh = await tx.get(due.docs[index].ref);
        const game = fresh.data();
        if (!fresh.exists || game.nextWakeAt !== seen) return; // a newer write already moved it
        if (game.status === 'COMPLETED') tx.update(fresh.ref, { nextWakeAt: FieldValue.delete() });
        else tx.update(fresh.ref, { nextWakeAt: iso(Date.now() + 5 * 60 * 1000), tickFailures: FieldValue.increment(1) });
      }).catch(error => console.error('Could not back off game', due.docs[index].id, error));
    }));
    await sweepStaleLobbies(Date.now());
  });
  return handlers;
}

module.exports = { createMultiplayer };
