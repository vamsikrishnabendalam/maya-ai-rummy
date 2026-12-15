'use strict';

const test = require('node:test');
const assert = require('node:assert');
const { generateKeyPairSync, createSign } = require('node:crypto');
const { adRewardStatus, grantInTx, verifySsvQuery, AD_REWARD } = require('../adRewards');

const NOW = Date.parse('2026-12-14T12:00:00Z');
const TODAY = '2026-12-14';

test('limits: guests, blocked accounts, daily cap and cooldown', () => {
  assert.match(adRewardStatus(null, NOW).refusal, /profile/);
  assert.match(adRewardStatus({ isGuest: true }, NOW).refusal, /Sign in/);
  assert.match(adRewardStatus({ accountStatus: 'BLOCKED' }, NOW).refusal, /cannot earn/);
  assert.deepStrictEqual(adRewardStatus({}, NOW), { remaining: AD_REWARD.dailyLimit, refusal: null });
  const capped = { adRewardDate: TODAY, adRewardCount: AD_REWARD.dailyLimit };
  assert.match(adRewardStatus(capped, NOW).refusal, /tomorrow/);
  // Yesterday's count doesn't carry over.
  assert.strictEqual(adRewardStatus({ adRewardDate: '2026-12-13', adRewardCount: 5 }, NOW).remaining, AD_REWARD.dailyLimit);
  const cooling = adRewardStatus({ adRewardDate: TODAY, adRewardCount: 1, lastAdRewardAt: NOW - 5000 }, NOW);
  assert.strictEqual(cooling.remaining, AD_REWARD.dailyLimit - 1);
  assert.match(cooling.refusal, /Next reward video/);
});

function fakeTx() {
  const writes = [];
  return {
    writes,
    create: (ref, data) => writes.push(['create', ref.id, data]),
    update: (ref, data) => writes.push(['update', ref.id, data]),
  };
}
const fakeDb = { collection: name => ({ doc: id => ({ id: `${name}/${id}` }) }) };

test('a pending session grants coins once and records the count', () => {
  const tx = fakeTx();
  const profile = { coins: 40, adRewardDate: TODAY, adRewardCount: 2 };
  const reply = grantInTx(fakeDb, tx, {
    session: { status: 'PENDING', createdAt: NOW - 20000, uid: 'u1' },
    sessionRef: { id: 's1' }, userRef: { id: 'u1' }, profile, now: NOW, source: 'APP',
  });
  assert.deepStrictEqual(reply, { status: 'GRANTED', coins: 100, newBalance: 140, remaining: 2 });
  const ledger = tx.writes.find(([kind]) => kind === 'create');
  assert.strictEqual(ledger[1], 'coinTransactions/adreward_s1');
  assert.strictEqual(ledger[2].type, 'AD_REWARD');
  const user = tx.writes.find(([kind, id]) => kind === 'update' && id === 'u1')[2];
  assert.strictEqual(user.coins, 140);
  assert.strictEqual(user.adRewardCount, 3);
  assert.strictEqual(user.lastAdRewardAt, NOW);
});

test('granted, expired and over-limit sessions give nothing more', () => {
  const tx = fakeTx();
  const again = grantInTx(fakeDb, tx, {
    session: { status: 'GRANTED', coins: 100 }, sessionRef: { id: 's1' }, userRef: { id: 'u1' },
    profile: { coins: 140 }, now: NOW, source: 'SSV',
  });
  assert.strictEqual(again.newBalance, 140);
  assert.strictEqual(tx.writes.length, 0);
  assert.throws(() => grantInTx(fakeDb, tx, {
    session: { status: 'PENDING', createdAt: NOW - AD_REWARD.sessionTtlMs - 1 }, sessionRef: { id: 's2' },
    userRef: { id: 'u1' }, profile: {}, now: NOW, source: 'APP',
  }), /expired/);
  assert.throws(() => grantInTx(fakeDb, tx, {
    session: { status: 'PENDING', createdAt: NOW - 20000 }, sessionRef: { id: 's3' }, userRef: { id: 'u1' },
    profile: { adRewardDate: TODAY, adRewardCount: AD_REWARD.dailyLimit }, now: NOW, source: 'APP',
  }), /tomorrow/);
  assert.strictEqual(tx.writes.length, 0);
});

test('SSV callbacks are accepted only with a valid signature', () => {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const keys = new Map([['42', publicKey.export({ type: 'spki', format: 'pem' })]]);
  const content = 'ad_network=5450213213286189855&ad_unit=1234&custom_data=' + 'a'.repeat(32) +
    '&reward_amount=1&reward_item=coins&timestamp=1700000000000&transaction_id=abc&user_id=u1';
  const signature = createSign('SHA256').update(content).sign(privateKey).toString('base64url');
  const query = `${content}&signature=${signature}&key_id=42`;
  const params = verifySsvQuery(query, keys);
  assert.strictEqual(params.user_id, 'u1');
  assert.strictEqual(params.custom_data, 'a'.repeat(32));
  // Tampered user, unknown key, missing signature.
  assert.strictEqual(verifySsvQuery(query.replace('user_id=u1', 'user_id=u2'), keys), null);
  assert.strictEqual(verifySsvQuery(query.replace('key_id=42', 'key_id=7'), keys), null);
  assert.strictEqual(verifySsvQuery(content, keys), null);
});

test('only our own rewarded ad units count', () => {
  const { allowedAdUnits } = require('../adRewards');
  const units = allowedAdUnits({ ADMOB_REWARDED_AD_UNITS: 'ca-app-pub-1/111, 222' });
  assert.deepStrictEqual([...units].sort(), ['111', '222']);
  assert.strictEqual(allowedAdUnits({}).size, 0);
});

test('an unknown key id forces a refetch; empty key lists are refused', async () => {
  const { verifierKeys } = require('../adRewards');
  let fetches = 0;
  const reply = keys => async () => { fetches++; return { ok: true, json: async () => ({ keys }) }; };
  const t0 = 10 * 86400_000;
  await verifierKeys(reply([{ keyId: 1, pem: 'A' }]), t0);
  await verifierKeys(reply([{ keyId: 1, pem: 'A' }]), t0 + 1000, '1');
  assert.strictEqual(fetches, 1);
  const rotated = await verifierKeys(reply([{ keyId: 2, pem: 'B' }]), t0 + 120_000, '2');
  assert.strictEqual(fetches, 2);
  assert.ok(rotated.has('2'));
  await assert.rejects(verifierKeys(reply([]), t0 + 13 * 3600_000), /empty/);
});
