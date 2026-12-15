'use strict';

// Premium: a Google Play subscription that removes ads.
//
// The app never decides who is premium. After a purchase it sends Google's
// purchase token to verifyPlayPurchase; we ask Google Play for the
// subscription's real state, acknowledge it (Google refunds purchases that
// aren't acknowledged within 3 days), and save the result on the player's
// profile as `premium`. Renewals, cancellations, refunds and expiry arrive as
// Real-time Developer Notifications on the Pub/Sub topic PLAY_RTDN_TOPIC
// (default "play-billing") and update the same field.
//
// Setup (Play Console):
//   * Create subscription product "maya_premium" with base plans "monthly"
//     and "yearly" (or set PLAY_SUBSCRIPTION_IDS).
//   * Users and permissions: invite this project's functions service account
//     with "View financial data" and "Manage orders and subscriptions".
//   * Monetization setup → Real-time developer notifications: topic
//     projects/<project>/topics/play-billing (grant
//     google-play-developer-notifications@system.gserviceaccount.com publish).

const { createHash } = require('node:crypto');
const { GameError, requireState } = require('./engine/multiplayer');

const PACKAGE_NAME = 'com.maya.rummy.maya_ai_rummy_mobile';
const API = 'https://androidpublisher.googleapis.com/androidpublisher/v3/applications';
const ENTITLED_STATES = new Set([
  'SUBSCRIPTION_STATE_ACTIVE',
  'SUBSCRIPTION_STATE_IN_GRACE_PERIOD',
  // Cancelled but paid up: premium until the period ends.
  'SUBSCRIPTION_STATE_CANCELED',
]);

const sha256 = value => createHash('sha256').update(String(value)).digest('hex');

/** What the app sends to Google as the purchase's account id. */
const accountIdFor = uid => sha256(`maya:${uid}`);

function subscriptionIds(env = process.env) {
  return new Set(String(env.PLAY_SUBSCRIPTION_IDS || 'maya_premium').split(',').map(id => id.trim()).filter(Boolean));
}

/**
 * Turns Google's SubscriptionPurchaseV2 into the `premium` profile field.
 * Premium only if the state entitles it and the period hasn't ended.
 */
function premiumFrom(sub, now, allowedIds = subscriptionIds()) {
  const items = (sub.lineItems || []).filter(item => allowedIds.has(item.productId));
  const latest = items
    .map(item => ({ item, expires: Date.parse(item.expiryTime || '') }))
    .filter(entry => Number.isFinite(entry.expires))
    .sort((a, b) => b.expires - a.expires)[0];
  const expiresAt = latest ? latest.expires : 0;
  const active = ENTITLED_STATES.has(sub.subscriptionState) && expiresAt > now;
  return {
    active,
    source: 'PLAY',
    productId: latest?.item.productId || null,
    basePlanId: latest?.item.offerDetails?.basePlanId || null,
    expiresAt: expiresAt ? new Date(expiresAt).toISOString() : null,
    autoRenew: latest?.item.autoRenewingPlan?.autoRenewEnabled === true,
    state: sub.subscriptionState || 'UNKNOWN',
    test: Boolean(sub.testPurchase),
    updatedAt: new Date(now).toISOString(),
  };
}

/** Google Play Developer API calls, through the functions service account. */
function playApi(fetchImpl = (...args) => fetch(...args)) {
  let client = null;
  async function authHeaders() {
    if (!client) {
      const { GoogleAuth } = require('google-auth-library');
      client = await new GoogleAuth({ scopes: ['https://www.googleapis.com/auth/androidpublisher'] }).getClient();
    }
    return client.getRequestHeaders();
  }
  async function call(method, path, body) {
    const reply = await fetchImpl(`${API}/${PACKAGE_NAME}/${path}`, {
      method,
      headers: { ...(await authHeaders()), 'Content-Type': 'application/json' },
      body: body ? JSON.stringify(body) : undefined,
    });
    if (reply.status === 404 || reply.status === 410) return null;
    if (!reply.ok) throw new Error(`Play API ${method} ${path.split('/')[0]}: HTTP ${reply.status}`);
    const text = await reply.text();
    return text ? JSON.parse(text) : {};
  }
  return {
    getSubscription: token => call('GET', `purchases/subscriptionsv2/tokens/${encodeURIComponent(token)}`),
    acknowledge: (productId, token) => call('POST',
      `purchases/subscriptions/${encodeURIComponent(productId)}/tokens/${encodeURIComponent(token)}:acknowledge`, {}),
  };
}

function createPremium(functions, db, adminEmails = [], { play = playApi() } = {}) {
  const users = db.collection('users');
  const purchases = db.collection('playPurchases');
  const isAdmin = token => token.role === 'ADMIN' ||
    (token.email_verified === true && adminEmails.includes((token.email || '').toLowerCase()));

  function onCall(handler, adminOnly = false) {
    return functions.https.onCall(async (data, context) => {
      if (!context.auth) throw new functions.https.HttpsError('unauthenticated', 'Sign in first.');
      if (adminOnly && !isAdmin(context.auth.token)) {
        throw new functions.https.HttpsError('permission-denied', 'Administrative privileges required.');
      }
      try {
        return await handler(data || {}, context.auth);
      } catch (error) {
        if (error instanceof GameError) throw new functions.https.HttpsError(error.code, error.message);
        throw error;
      }
    });
  }

  /**
   * Checks [token] with Google and saves the result for its owner. [uid] is
   * the caller for app purchases, or null for notifications (then the owner
   * comes from our purchase record).
   */
  async function sync(token, uid) {
    if (uid) {
      // Checked before calling Google: a profile must exist to hold Premium,
      // and each player gets one check every few seconds (API quota).
      const userRef = users.doc(uid);
      const profile = (await userRef.get()).data();
      requireState(profile, 'Finish setting up your profile first, then restore your purchase.', 'failed-precondition');
      const last = Date.parse(profile.premiumCheckedAt || '') || 0;
      requireState(Date.now() - last >= 3000, 'Please wait a moment and try again.', 'resource-exhausted');
      await userRef.update({ premiumCheckedAt: new Date().toISOString() });
    }
    const sub = await play.getSubscription(token);
    requireState(sub, 'Google Play does not know this purchase.', 'not-found');
    const now = Date.now();
    const premium = premiumFrom(sub, now);
    requireState(premium.productId, 'This is not a Maya Rummy Premium purchase.', 'invalid-argument');
    const recordRef = purchases.doc(sha256(token));
    const owner = await db.runTransaction(async tx => {
      const record = (await tx.get(recordRef)).data();
      const accountId = sub.externalAccountIdentifiers?.obfuscatedExternalAccountId;
      let ownerUid = record?.uid || null;
      if (!ownerUid && sub.linkedPurchaseToken) {
        // Upgrade/downgrade or resubscribe: Google issues a new token that
        // points at the old one, which we already linked to an account.
        ownerUid = (await tx.get(purchases.doc(sha256(sub.linkedPurchaseToken)))).data()?.uid || null;
      }
      if (uid) {
        // A purchase belongs to the account that bought it; it can't be
        // passed around to unlock premium on other accounts.
        requireState(!ownerUid || ownerUid === uid, 'This purchase belongs to another Maya Rummy account.', 'permission-denied');
        requireState(!accountId || accountId === accountIdFor(uid),
          'This purchase was made from another Maya Rummy account.', 'permission-denied');
        ownerUid = uid;
      }
      if (!ownerUid) return null;
      const userRef = users.doc(ownerUid);
      const profile = (await tx.get(userRef)).data();
      // Keep the newest subscription: an old token's expiry must not
      // overwrite a newer one's (upgrades, resubscribing).
      const current = profile?.premium;
      const currentEnds = current?.expiresAt ? Date.parse(current.expiresAt) : Infinity;
      const currentLive = current?.active === true && currentEnds > now;
      // Don't let an old token's expiry end a newer subscription, and don't
      // cut short a longer admin grant.
      const keep = currentLive && current.purchaseKey !== recordRef.id &&
        (!premium.active || (current.source === 'ADMIN' && currentEnds > Date.parse(premium.expiresAt)));
      tx.set(recordRef, {
        uid: ownerUid, productId: premium.productId, state: premium.state,
        expiresAt: premium.expiresAt, linkedPurchaseTokenKey: sub.linkedPurchaseToken ? sha256(sub.linkedPurchaseToken) : null,
        updatedAt: premium.updatedAt, ...(record ? {} : { createdAt: premium.updatedAt }),
      }, { merge: true });
      requireState(profile || !uid, 'Finish setting up your profile first.', 'failed-precondition');
      if (!keep && profile) tx.update(userRef, { premium: { ...premium, purchaseKey: recordRef.id } });
      return ownerUid;
    });
    if (owner && sub.acknowledgementState === 'ACKNOWLEDGEMENT_STATE_PENDING' && premium.active) {
      // The app also acknowledges (completePurchase), so a failure here is
      // retried there and must not fail the whole check.
      try {
        await play.acknowledge(premium.productId, token);
      } catch (error) {
        console.warn('Play acknowledge failed; the app will acknowledge:', error.message);
      }
    }
    return { owner, premium };
  }

  const verifyPlayPurchase = onCall(async (data, auth) => {
    const token = typeof data.purchaseToken === 'string' ? data.purchaseToken.trim() : '';
    requireState(token.length >= 10 && token.length <= 4096, 'Missing purchase token.', 'invalid-argument');
    const { premium } = await sync(token, auth.uid);
    return { premium };
  });

  const topic = process.env.PLAY_RTDN_TOPIC || 'play-billing';
  // failurePolicy: a thrown error (e.g. Google API outage) makes Pub/Sub
  // redeliver the notice instead of dropping a renewal.
  const playBillingNotification = functions.runWith({ failurePolicy: true }).pubsub.topic(topic).onPublish(async message => {
    const body = message.json || {};
    if (body.packageName && body.packageName !== PACKAGE_NAME) return;
    const note = body.subscriptionNotification;
    if (!note?.purchaseToken) {
      if (body.testNotification) console.log('Play RTDN test notification received');
      return;
    }
    try {
      const { owner } = await sync(note.purchaseToken, null);
      if (!owner) console.log('RTDN for a purchase not yet linked to an account; the app will link it.');
    } catch (error) {
      if (error instanceof GameError) return void console.warn('RTDN ignored:', error.message);
      throw error; // let Pub/Sub retry
    }
  });

  // Admin: give premium for [days] days (support, testers), or 0 to remove.
  const adminSetPremium = onCall(async (data, auth) => {
    const targetUid = typeof data.targetUid === 'string' ? data.targetUid : '';
    const days = Number(data.days);
    requireState(targetUid && Number.isInteger(days) && days >= 0 && days <= 3660, 'Invalid request.', 'invalid-argument');
    const ref = users.doc(targetUid);
    const now = Date.now();
    await db.runTransaction(async tx => {
      const profile = (await tx.get(ref)).data();
      requireState(profile, 'Player not found.', 'not-found');
      const premium = days === 0
        ? { active: false, source: 'ADMIN', state: 'REVOKED', expiresAt: null, updatedAt: new Date(now).toISOString() }
        : { active: true, source: 'ADMIN', state: 'GRANTED', productId: 'admin_grant', autoRenew: false,
          expiresAt: new Date(now + days * 86400_000).toISOString(), updatedAt: new Date(now).toISOString() };
      tx.update(ref, { premium });
      const audit = db.collection('adminAuditLogs').doc();
      tx.create(audit, {
        auditId: audit.id, adminUid: auth.uid, adminEmail: auth.token.email || '', targetUid,
        action: days === 0 ? 'REVOKE_PREMIUM' : 'GRANT_PREMIUM', days,
        reason: typeof data.reason === 'string' ? data.reason.slice(0, 200) : '', timestamp: new Date(now).toISOString(),
      });
    });
    return { success: true };
  }, true);

  return { verifyPlayPurchase, playBillingNotification, adminSetPremium };
}

module.exports = { createPremium, premiumFrom, accountIdFor, subscriptionIds, PACKAGE_NAME };
