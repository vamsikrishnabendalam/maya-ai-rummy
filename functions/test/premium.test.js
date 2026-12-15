'use strict';

const test = require('node:test');
const assert = require('node:assert');
const { createPremium, premiumFrom, accountIdFor } = require('../premium');

const NOW = Date.now();
// Each verify is throttled per player; tests move the clock past it.
const skipThrottle = store => { for (const [k, v] of store) if (k.startsWith('users/')) delete v.premiumCheckedAt; };
const iso = ms => new Date(ms).toISOString();
const sub = (state, expiresInMs, extra = {}) => ({
  subscriptionState: state,
  acknowledgementState: 'ACKNOWLEDGEMENT_STATE_PENDING',
  lineItems: [{ productId: 'maya_premium', expiryTime: iso(NOW + expiresInMs),
    offerDetails: { basePlanId: 'monthly' }, autoRenewingPlan: { autoRenewEnabled: true } }],
  ...extra,
});

test('premium only for entitled states within the paid period', () => {
  assert.strictEqual(premiumFrom(sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000), NOW).active, true);
  assert.strictEqual(premiumFrom(sub('SUBSCRIPTION_STATE_IN_GRACE_PERIOD', 86400_000), NOW).active, true);
  // Cancelled keeps premium until the period ends.
  assert.strictEqual(premiumFrom(sub('SUBSCRIPTION_STATE_CANCELED', 86400_000), NOW).active, true);
  assert.strictEqual(premiumFrom(sub('SUBSCRIPTION_STATE_CANCELED', -1000), NOW).active, false);
  for (const state of ['SUBSCRIPTION_STATE_ON_HOLD', 'SUBSCRIPTION_STATE_PAUSED', 'SUBSCRIPTION_STATE_EXPIRED',
    'SUBSCRIPTION_STATE_PENDING']) {
    assert.strictEqual(premiumFrom(sub(state, 86400_000), NOW).active, false, state);
  }
  const other = { subscriptionState: 'SUBSCRIPTION_STATE_ACTIVE', lineItems: [{ productId: 'something_else', expiryTime: iso(NOW + 1e9) }] };
  assert.strictEqual(premiumFrom(other, NOW).productId, null);
});

// Minimal Firestore + Functions doubles.
function harness(playReplies) {
  const store = new Map();
  const ref = (col, id) => ({ id, path: `${col}/${id}` });
  const snap = r => ({ exists: store.has(r.path), data: () => store.get(r.path) });
  const tx = {
    get: async r => snap(r),
    set: (r, data, opts) => store.set(r.path, opts?.merge ? { ...(store.get(r.path) || {}), ...data } : data),
    update: (r, data) => store.set(r.path, { ...store.get(r.path), ...data }),
    create: (r, data) => store.set(r.path, data),
  };
  let auto = 0;
  const db = {
    collection: col => ({ doc: id => {
      const r = ref(col, id ?? `auto${auto++}`);
      return { ...r, get: async () => snap(r), update: async data => tx.update(r, data) };
    } }),
    runTransaction: fn => fn(tx),
  };
  class HttpsError extends Error { constructor(code, message) { super(message); this.code = code; } }
  const functions = {
    https: { onCall: fn => fn, HttpsError },
    runWith: () => ({ pubsub: { topic: () => ({ onPublish: fn => fn }) } }),
  };
  const acks = [];
  const play = {
    getSubscription: async token => playReplies[token] ?? null,
    acknowledge: async (productId, token) => {
      if (token.startsWith('fail_ack')) throw new Error('Play API 503');
      acks.push(token);
    },
  };
  const api = createPremium(functions, db, ['admin@x.com'], { play });
  return { api, store, acks };
}
const ctx = uid => ({ auth: { uid, token: { email_verified: true, email: `${uid}@x.com` } } });

test('a verified purchase makes the buyer premium and is acknowledged', async () => {
  const { api, store, acks } = harness({
    token_a_123456: sub('SUBSCRIPTION_STATE_ACTIVE', 30 * 86400_000, {
      externalAccountIdentifiers: { obfuscatedExternalAccountId: accountIdFor('u1') } }),
  });
  store.set('users/u1', { uid: 'u1' });
  const reply = await api.verifyPlayPurchase({ purchaseToken: 'token_a_123456' }, ctx('u1'));
  assert.strictEqual(reply.premium.active, true);
  assert.strictEqual(store.get('users/u1').premium.active, true);
  assert.deepStrictEqual(acks, ['token_a_123456']);
});

test('a purchase cannot unlock premium on another account', async () => {
  const { api, store } = harness({
    token_b_123456: sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000, {
      externalAccountIdentifiers: { obfuscatedExternalAccountId: accountIdFor('u1') } }),
  });
  store.set('users/u1', { uid: 'u1' });
  store.set('users/u2', { uid: 'u2' });
  await assert.rejects(api.verifyPlayPurchase({ purchaseToken: 'token_b_123456' }, ctx('u2')), /another Maya Rummy account/);
  await api.verifyPlayPurchase({ purchaseToken: 'token_b_123456' }, ctx('u1'));
  skipThrottle(store);
  // Even without an account id on the purchase, the first owner keeps it.
  assert.strictEqual(store.get('users/u2').premium, undefined);
  await assert.rejects(api.verifyPlayPurchase({ purchaseToken: 'token_b_123456' }, ctx('u2')), /another/);
});

test('notifications update the owner; an old expired token does not cancel a newer one', async () => {
  const replies = {
    old_token_123: sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000),
    new_token_123: sub('SUBSCRIPTION_STATE_ACTIVE', 60 * 86400_000),
  };
  const { api, store } = harness(replies);
  store.set('users/u1', { uid: 'u1' });
  await api.verifyPlayPurchase({ purchaseToken: 'old_token_123' }, ctx('u1'));
  skipThrottle(store);
  await api.verifyPlayPurchase({ purchaseToken: 'new_token_123' }, ctx('u1'));
  replies.old_token_123 = sub('SUBSCRIPTION_STATE_EXPIRED', -1000);
  await api.playBillingNotification({ json: { subscriptionNotification: { purchaseToken: 'old_token_123' } } });
  assert.strictEqual(store.get('users/u1').premium.active, true);
  replies.new_token_123 = sub('SUBSCRIPTION_STATE_EXPIRED', -1000);
  await api.playBillingNotification({ json: { subscriptionNotification: { purchaseToken: 'new_token_123' } } });
  assert.strictEqual(store.get('users/u1').premium.active, false);
  // Unknown token: nothing happens, no throw.
  await api.playBillingNotification({ json: { subscriptionNotification: { purchaseToken: 'zzz_unknown_token' } } });
});

test('admins can grant and revoke premium; others cannot', async () => {
  const { api, store } = harness({});
  store.set('users/u9', { uid: 'u9' });
  await api.adminSetPremium({ targetUid: 'u9', days: 30 }, { auth: { uid: 'a', token: { email_verified: true, email: 'admin@x.com' } } });
  assert.strictEqual(store.get('users/u9').premium.active, true);
  await assert.rejects(api.adminSetPremium({ targetUid: 'u9', days: 0 }, ctx('u9')), /Administrative/);
  await api.adminSetPremium({ targetUid: 'u9', days: 0 }, { auth: { uid: 'a', token: { role: 'ADMIN' } } });
  assert.strictEqual(store.get('users/u9').premium.active, false);
});

test('an upgrade token is linked to the old purchase owner and acknowledged', async () => {
  const replies = { first_token_1: sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000) };
  const { api, store, acks } = harness(replies);
  store.set('users/u1', { uid: 'u1' });
  await api.verifyPlayPurchase({ purchaseToken: 'first_token_1' }, ctx('u1'));
  replies.upgraded_tok = sub('SUBSCRIPTION_STATE_ACTIVE', 365 * 86400_000, { linkedPurchaseToken: 'first_token_1' });
  await api.playBillingNotification({ json: { subscriptionNotification: { purchaseToken: 'upgraded_tok' } } });
  replies.first_token_1 = sub('SUBSCRIPTION_STATE_EXPIRED', -1000);
  await api.playBillingNotification({ json: { subscriptionNotification: { purchaseToken: 'first_token_1' } } });
  assert.strictEqual(store.get('users/u1').premium.active, true);
  assert.ok(acks.includes('upgraded_tok'));
});

test('no profile: refused before anything is saved; rapid repeats throttled', async () => {
  const { api, store } = harness({ token_c_123456: sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000) });
  await assert.rejects(api.verifyPlayPurchase({ purchaseToken: 'token_c_123456' }, ctx('nobody')), /profile/);
  assert.strictEqual([...store.keys()].some(k => k.startsWith('playPurchases/')), false);
  store.set('users/u1', { uid: 'u1' });
  await api.verifyPlayPurchase({ purchaseToken: 'token_c_123456' }, ctx('u1'));
  await assert.rejects(api.verifyPlayPurchase({ purchaseToken: 'token_c_123456' }, ctx('u1')), /wait/);
});

test('a failed acknowledge does not fail the purchase check', async () => {
  const { api, store } = harness({ fail_ack_123456: sub('SUBSCRIPTION_STATE_ACTIVE', 86400_000) });
  store.set('users/u1', { uid: 'u1' });
  const reply = await api.verifyPlayPurchase({ purchaseToken: 'fail_ack_123456' }, ctx('u1'));
  assert.strictEqual(reply.premium.active, true);
});
