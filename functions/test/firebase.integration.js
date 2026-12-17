const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { after, test } = require('node:test');
const admin = require('firebase-admin');
const functions = require('firebase-functions');
const { createMultiplayer } = require('../multiplayer');

const project = 'demo-maya-rummy';
const authHost = process.env.FIREBASE_AUTH_EMULATOR_HOST;
const firestoreHost = process.env.FIRESTORE_EMULATOR_HOST;
const functionsHost = process.env.MAYA_FUNCTIONS_EMULATOR_HOST || '127.0.0.1:5001';
assert.match(authHost || '', /^(127\.0\.0\.1|localhost):\d+$/);
assert.match(firestoreHost || '', /^(127\.0\.0\.1|localhost):\d+$/);
assert.match(functionsHost, /^(127\.0\.0\.1|localhost):\d+$/);
admin.initializeApp({ projectId: project });
const db = admin.firestore();

after(async () => {
  await db.terminate();
  await admin.app().delete();
});

async function authRequest(method, data) {
  const response = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/accounts:${method}?key=demo`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ...data, returnSecureToken: true }),
  });
  assert.equal(response.ok, true, await response.clone().text());
  return response.json();
}

async function newPlayer(name) {
  const email = `${randomUUID()}@example.test`;
  const password = 'local-emulator-account';
  const created = await authRequest('signUp', { email, password });
  await admin.auth().updateUser(created.localId, { emailVerified: true });
  const auth = await authRequest('signInWithPassword', { email, password });
  const session = { uid: auth.localId, token: auth.idToken, name };
  await Promise.all([1, 2].map(() => call('createUserAccount', session, {
    name, dateOfBirth: '1990-01-01', country: 'India',
  })));
  assert.equal((await db.collection('users').doc(session.uid).get()).data().coins, 5000);
  return session;
}

async function call(name, session, data) {
  const response = await fetch(`http://${functionsHost}/${project}/us-central1/${name}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${session.token}` },
    body: JSON.stringify({ data }),
  });
  const body = await response.json();
  if (!response.ok || body.error) {
    const error = new Error(body.error?.message || `${name} failed`);
    error.status = body.error?.status;
    throw error;
  }
  return body.result;
}

async function clientRead(path, session) {
  return fetch(`http://${firestoreHost}/v1/projects/${project}/databases/(default)/documents/${path}`, {
    headers: { Authorization: `Bearer ${session.token}` },
  });
}

function action(gameId, session, kind, data = {}) {
  return call('gameAction', session, { gameId, action: kind, ...data });
}

function handRef(game, session) {
  return game.collection('privateHands').doc(session.uid);
}

test('a protected coin match has one deal, coherent card versions, one round result and one payout', async () => {
  const [host, second, third] = await Promise.all(['Host', 'Second', 'Third'].map(newPlayer));
  const request = { actionId: randomUUID(), maxPlayers: 3, entryType: 'COIN', entryCoins: 100,
    jokerMode: 'CLOSED', turnTimerSeconds: 0, password: 'private-test-room' };
  const [table, replay] = await Promise.all([1, 2].map(() => call('createTable', host, request)));
  assert.deepEqual(replay, table);
  await assert.rejects(call('joinTable', second, { roomCode: table.roomCode, password: 'different' }),
    error => error.status === 'PERMISSION_DENIED');
  await Promise.all([second, third, second].map(session => call('joinTable', session,
    { roomCode: table.roomCode, password: request.password })));
  const tableRef = db.collection('tables').doc(table.tableId);
  const lobby = (await tableRef.get()).data();
  assert.equal(lobby.playerCount, 3);
  assert.equal(lobby.players.length, new Set(lobby.players.map(player => player.seatIndex)).size);
  assert.equal(lobby.prizePool, 300);
  assert.equal(lobby.passwordHash, undefined);

  const [firstStart, secondStart] = await Promise.all([1, 2].map(() => call('startGame', host, { tableId: table.tableId })));
  assert.deepEqual(firstStart, secondStart);
  const { gameId } = firstStart;
  const game = db.collection('games').doc(gameId);
  const deal = (await game.get()).data();
  assert.equal(deal.openJoker, null);
  assert.equal(deal.closedDeck, undefined);
  assert.equal(deal.turnDeadline, null);
  assert.equal((await clientRead(`games/${gameId}`, second)).status, 200);
  assert.equal((await clientRead(`games/${gameId}/privateHands/${second.uid}`, second)).status, 200);
  assert.equal((await clientRead(`games/${gameId}/privateHands/${host.uid}`, second)).status, 403);
  assert.equal((await clientRead(`games/${gameId}/serverState/deck`, second)).status, 403);

  const drawRequest = { actionId: randomUUID(), expectedRound: 1, expectedTurnNumber: 0 };
  const [firstDraw, secondDraw] = await Promise.all([1, 2].map(() => action(gameId, host, 'drawFromClosed', drawRequest)));
  assert.equal(secondDraw.drawnCard, firstDraw.drawnCard);
  assert.equal(secondDraw.status, firstDraw.status);
  const afterDraw = (await game.get()).data();
  const hostHand = (await handRef(game, host).get()).data();
  assert.equal(afterDraw.phase, 'DISCARD_PHASE');
  assert.equal(hostHand.cards.length, 14);
  assert.equal(hostHand.version, afterDraw.players.find(player => player.uid === host.uid).handVersion);
  await action(gameId, host, 'discardCard', { expectedRound: 1, expectedTurnNumber: 0, card: firstDraw.drawnCard });
  const nextUid = (await game.get()).data().currentTurnPlayerId;
  const next = [second, third].find(session => session.uid === nextUid);
  const open = await action(gameId, next, 'drawFromOpen', { expectedRound: 1, expectedTurnNumber: 1 });
  assert.equal(open.drawnCard, firstDraw.drawnCard);
  await assert.rejects(action(gameId, next, 'discardCard', { card: open.drawnCard }), /open pile/);

  // Install a complete, deterministic deal for the declaration and settlement race.
  const groups = [[1, 2, 3], [14, 15, 16], [8, 21, 34, 47], [23, 36, 49]];
  const finish = 45;
  const joker = 51;
  const openCard = 46;
  const shoe = Array.from({ length: 108 }, (_, id) => id).filter(id => ![finish, joker, openCard, ...groups.flat()].includes(id));
  const secondHand = shoe.splice(0, 13);
  const thirdHand = shoe.splice(0, 13);
  const batch = db.batch();
  batch.update(game, { currentTurnPlayerId: host.uid, turnNumber: 2, phase: 'DISCARD_PHASE',
    openPile: [openCard], cardDrawnFromOpenThisTurn: finish, closedDeckRemaining: shoe.length });
  batch.update(game.collection('serverState').doc('deck'), { hiddenCards: shoe, joker });
  batch.update(handRef(game, host), { cards: [...groups.flat(), finish] });
  batch.update(handRef(game, second), { cards: secondHand });
  batch.update(handRef(game, third), { cards: thirdHand });
  await batch.commit();

  const declared = await action(gameId, host, 'declareGame', { expectedRound: 1, expectedTurnNumber: 2, card: finish, groups });
  assert.equal(declared.isValid, true);
  assert.equal(declared.status, 'DECLARING');
  assert.equal((await handRef(game, host).get()).data().revealedJoker, joker);
  assert.equal((await game.get()).data().openJoker, null);
  await Promise.all([[second, secondHand], [third, thirdHand]].map(([session, cards]) =>
    action(gameId, session, 'submitFinalHand', { actionId: randomUUID(), expectedRound: 1, groups: [cards] })));
  const completed = (await game.get()).data();
  assert.equal(completed.status, 'COMPLETED');
  assert.equal(completed.winnerPlayerId, host.uid);
  assert.equal(completed.roundHistory.length, 1);
  assert.equal(completed.finalResults.length, 3);
  const balance = (await db.collection('users').doc(host.uid).get()).data();
  assert.equal(balance.gamesPlayed, 1);
  assert.equal(balance.gamesWon, 1);
  const payout = await db.collection('coinTransactions').doc(`payout_${gameId}`).get();
  assert.equal(payout.data().amount, 300);
  assert.equal(payout.data().balanceBefore, 4850);
  assert.equal((await tableRef.get()).data().status, 'FINISHED');
});

test('competing daily claims commit one set of coins, XP and ledger entries', async () => {
  const player = await newPlayer('Daily');
  const results = await Promise.allSettled([1, 2].map(() => call('claimDailyReward', player, {})));
  assert.equal(results.filter(result => result.status === 'fulfilled').length, 1);
  assert.equal(results.find(result => result.status === 'rejected').reason.status, 'ALREADY_EXISTS');
  const profile = (await db.collection('users').doc(player.uid).get()).data();
  assert.equal(profile.coins, 5100);
  assert.equal(profile.xp, 20);
  assert.match(profile.lastRewardDate, /^\d{4}-\d{2}-\d{2}$/);
  const entries = await db.collection('coinTransactions').where('uid', '==', player.uid).get();
  assert.equal(entries.docs.filter(doc => doc.data().type === 'DAILY_LOGIN_REWARD').length, 1);
});

test('an object-format save migrates and peers can advance an expired discard once', async () => {
  const [host, peer] = await Promise.all(['Legacy host', 'Lobby peer'].map(newPlayer));
  const table = await call('createTable', host, { maxPlayers: 2, gameMode: 'Best of 2 Deals' });
  await call('joinTable', peer, { roomCode: table.roomCode });
  const { gameId } = await call('startGame', host, { tableId: table.tableId });
  const game = db.collection('games').doc(gameId);
  const deck = game.collection('serverState').doc('deck');
  const gameBefore = (await game.get()).data();
  const deckBefore = (await deck.get()).data();
  const batch = db.batch();
  batch.update(game, {
    schemaVersion: admin.firestore.FieldValue.delete(),
    playerUids: admin.firestore.FieldValue.delete(),
    openJoker: { intVal: deckBefore.joker },
    openPile: gameBefore.openPile.map(intVal => ({ intVal })),
  });
  batch.set(deck, { hiddenCards: deckBefore.hiddenCards.map(intVal => ({ intVal })) });
  for (const session of [host, peer]) {
    const hand = (await handRef(game, session).get()).data();
    batch.set(handRef(game, session), { cards: hand.cards.map(intVal => ({ intVal })) });
  }
  await batch.commit();
  await action(gameId, peer, 'sync');
  const migrated = (await game.get()).data();
  assert.equal(migrated.schemaVersion, 2);
  assert.equal(migrated.openJoker, deckBefore.joker);
  assert.equal((await clientRead(`games/${gameId}`, peer)).status, 200);

  const picked = await action(gameId, host, 'drawFromOpen', { expectedRound: 1, expectedTurnNumber: 0 });
  await game.update({ turnDeadline: new Date(Date.now() - 5000).toISOString() });
  await Promise.all([1, 2].map(() => action(gameId, peer, 'tick')));
  const afterExpiry = (await game.get()).data();
  const repairedHand = (await handRef(game, host).get()).data();
  assert.equal(afterExpiry.turnNumber, 1);
  assert.equal(afterExpiry.currentTurnPlayerId, peer.uid);
  assert.equal(afterExpiry.players.find(player => player.uid === host.uid).misses, 1);
  assert.equal(repairedHand.cards.length, 13);
  assert.ok(repairedHand.cards.includes(picked.drawnCard));

  await action(gameId, peer, 'dropGame', { expectedRound: 1, expectedTurnNumber: 1 });
  const over = (await game.get()).data();
  assert.equal(over.status, 'ROUND_OVER');
  await game.update({ nextRoundStartTime: new Date(Date.now() - 2000).toISOString() });
  await Promise.all([host, peer].map(session => action(gameId, session, 'nextRound', { expectedRound: 1 })));
  const secondDeal = (await game.get()).data();
  assert.equal(secondDeal.status, 'IN_PROGRESS');
  assert.equal(secondDeal.currentRound, 2);
  assert.equal(secondDeal.turnNumber, 0);
  assert.equal((await handRef(game, host).get()).data().round, 2);
  assert.equal((await handRef(game, peer).get()).data().round, 2);

  const expired = new Date(Date.now() - 5000).toISOString();
  await game.update({ turnDeadline: expired, nextWakeAt: expired });
  // Invoke the scheduled handler independently of all player sessions.
  await createMultiplayer(functions, db).advanceExpiredGames.run({});
  const advancedByServer = (await game.get()).data();
  assert.equal(advancedByServer.turnNumber, 1);
  assert.notEqual(advancedByServer.currentTurnPlayerId, secondDeal.currentTurnPlayerId);
});
