'use strict';

// "Watch a video, get free coins".
//
// Every ad starts with startAdReward, which checks the daily limit and returns
// a single-use session id. The coins are granted once per session, by one of:
//   * AdMob server-side verification (SSV): AdMob calls admobRewardCallback
//     with a signed URL once the player has earned the reward. This is the
//     trusted path. Set ADMOB_REWARDED_AD_UNITS to our rewarded ad unit
//     numbers (comma separated, the part after the "/"): callbacks from any
//     other unit are ignored, because Google signs every publisher's
//     callbacks with the same keys. Then set ADMOB_SSV_REQUIRED=true so the
//     app's own claim is no longer accepted on Android/iOS.
//   * confirmAdReward from the app, after the ad SDK reports the reward. Used
//     on the web (no SSV there) and in apps until SSV is required. The daily
//     limit, a minimum watch time and single-use sessions bound what a
//     tampered client could take.

const { createVerify } = require('node:crypto');
const { randomBytes } = require('node:crypto');
const { GameError, requireState } = require('./engine/multiplayer');
const { walletEntry } = require('./economy');

const AD_REWARD = Object.freeze({
  coins: 100,
  dailyLimit: 5,
  // A rewarded video is at least ~15 s; the app can't claim faster than this.
  minWatchMs: 8_000,
  // Gap between two rewards.
  cooldownMs: 30_000,
  // Gap between two session starts, so sessions can't be mass-created.
  startGapMs: 5_000,
  sessionTtlMs: 30 * 60_000,
});

const VERIFIER_KEYS_URL = 'https://www.gstatic.com/admob/reward/verifier-keys.json';
const PLATFORMS = new Set(['android', 'ios', 'web']);

const day = ms => new Date(ms).toISOString().slice(0, 10);

/** Rewards left today for [profile], and why none can be given, if so. */
function adRewardStatus(profile, now) {
  if (!profile) return { remaining: 0, refusal: 'Complete your profile to earn coins.' };
  if (profile.isGuest === true) return { remaining: 0, refusal: 'Sign in to earn coins from videos.' };
  if (['BLOCKED', 'SUSPENDED', 'DELETING'].includes(profile.accountStatus)) {
    return { remaining: 0, refusal: 'This account cannot earn rewards.' };
  }
  const used = profile.adRewardDate === day(now) ? profile.adRewardCount || 0 : 0;
  const remaining = Math.max(0, AD_REWARD.dailyLimit - used);
  if (remaining === 0) return { remaining, refusal: 'You have watched all of today\'s reward videos. Come back tomorrow!' };
  const wait = (profile.lastAdRewardAt || 0) + AD_REWARD.cooldownMs - now;
  if (wait > 0) return { remaining, waitMs: wait, refusal: `Next reward video in ${Math.ceil(wait / 1000)} s.` };
  return { remaining, refusal: null };
}

/**
 * Grants a session's coins inside a transaction. Returns the reply for the
 * app. Granting an already granted session is a no-op that reports it again.
 */
function grantInTx(db, tx, { session, sessionRef, profile, userRef, now, source }) {
  if (session.status === 'GRANTED') {
    return { status: 'GRANTED', coins: session.coins, newBalance: profile.coins || 0, remaining: adRewardStatus(profile, now).remaining };
  }
  requireState(session.status === 'PENDING', 'This reward has expired.', 'failed-precondition');
  requireState(now - session.createdAt <= AD_REWARD.sessionTtlMs, 'This reward has expired.', 'deadline-exceeded');
  const status = adRewardStatus(profile, now);
  requireState(!status.refusal, status.refusal || '', 'resource-exhausted');
  const today = day(now);
  const count = (profile.adRewardDate === today ? profile.adRewardCount || 0 : 0) + 1;
  const newBalance = walletEntry(db, tx, userRef.id, profile, AD_REWARD.coins,
    `adreward_${sessionRef.id}`, 'AD_REWARD', sessionRef.id, now, 'system', `Rewarded video (${source})`);
  tx.update(userRef, {
    coins: profile.coins,
    lifetimeCoinsEarned: profile.lifetimeCoinsEarned,
    lifetimeCoinsSpent: profile.lifetimeCoinsSpent || 0,
    adRewardDate: today,
    adRewardCount: count,
    lastAdRewardAt: now,
    updatedAt: new Date(now).toISOString(),
  });
  tx.update(sessionRef, { status: 'GRANTED', grantedAt: now, source, coins: AD_REWARD.coins });
  return { status: 'GRANTED', coins: AD_REWARD.coins, newBalance, remaining: AD_REWARD.dailyLimit - count };
}

// --- AdMob server-side verification ---------------------------------------

let cachedKeys = null;
let cachedAt = 0;

/**
 * Google's current SSV public keys, cached for 12 h. [forKeyId] forces a
 * refetch (at most once a minute) when a callback names a key we don't know,
 * which is what happens right after Google rotates its keys.
 */
async function verifierKeys(fetchImpl = fetch, now = Date.now(), forKeyId = null) {
  const fresh = cachedKeys && now - cachedAt < 12 * 3600_000;
  const missing = forKeyId != null && cachedKeys && !cachedKeys.has(String(forKeyId));
  if (fresh && !(missing && now - cachedAt > 60_000)) return cachedKeys;
  const reply = await fetchImpl(VERIFIER_KEYS_URL);
  if (!reply.ok) throw new Error(`verifier keys: HTTP ${reply.status}`);
  const body = await reply.json();
  const keys = new Map((body.keys || []).map(key => [String(key.keyId), key.pem]));
  if (keys.size === 0) throw new Error('verifier keys: empty list');
  cachedKeys = keys;
  cachedAt = now;
  return cachedKeys;
}

/** Ad unit numbers allowed to credit coins through SSV. */
function allowedAdUnits(env = process.env) {
  return new Set(String(env.ADMOB_REWARDED_AD_UNITS || '')
    .split(',').map(unit => unit.trim().split('/').pop()).filter(Boolean));
}

/**
 * Checks an SSV callback's query string, exactly as AdMob sent it. The signed
 * content is everything before "&signature=". Returns the parsed parameters,
 * or null when the signature is missing or wrong.
 */
function verifySsvQuery(rawQuery, keys) {
  const at = rawQuery.indexOf('&signature=');
  if (at < 0) return null;
  const message = rawQuery.slice(0, at);
  const params = new URLSearchParams(rawQuery);
  const signature = params.get('signature');
  const pem = keys.get(String(params.get('key_id')));
  if (!signature || !pem) return null;
  try {
    const ok = createVerify('SHA256').update(message).verify(pem, Buffer.from(signature, 'base64url'));
    return ok ? Object.fromEntries(params) : null;
  } catch {
    return null;
  }
}

function createAdRewards(functions, db, { fetchImpl = (...args) => fetch(...args) } = {}) {
  const users = db.collection('users');
  const sessions = db.collection('adRewardSessions');
  const ssvRequired = () => process.env.ADMOB_SSV_REQUIRED === 'true';
  // With SSV required, web claims (which can't be verified) stay off unless
  // explicitly allowed; otherwise a client could just say it is a browser.
  const webAllowed = () => !ssvRequired() || process.env.WEB_AD_REWARDS === 'true';

  function onCall(handler) {
    return functions.https.onCall(async (data, context) => {
      if (!context.auth) throw new functions.https.HttpsError('unauthenticated', 'Sign in to earn coins.');
      try {
        return await handler(data || {}, context.auth);
      } catch (error) {
        if (error instanceof GameError) throw new functions.https.HttpsError(error.code, error.message);
        throw error;
      }
    });
  }

  const getAdRewardStatus = onCall(async (_, auth) => {
    const profile = (await users.doc(auth.uid).get()).data();
    const status = adRewardStatus(profile, Date.now());
    return { coins: AD_REWARD.coins, dailyLimit: AD_REWARD.dailyLimit, ...status };
  });

  const startAdReward = onCall(async (data, auth) => {
    const platform = PLATFORMS.has(data.platform) ? data.platform : 'android';
    requireState(auth.token.email_verified === true, 'Sign in with Google to earn coins.', 'permission-denied');
    requireState(platform !== 'web' || webAllowed(),
      'Free coin videos are available in the Maya Rummy app.', 'failed-precondition');
    const userRef = users.doc(auth.uid);
    const sessionId = randomBytes(16).toString('hex');
    return db.runTransaction(async tx => {
      const profile = (await tx.get(userRef)).data();
      const now = Date.now();
      const status = adRewardStatus(profile, now);
      requireState(!status.refusal, status.refusal || '', 'resource-exhausted');
      requireState(now - (profile.lastAdStartAt || 0) >= AD_REWARD.startGapMs,
        'Please wait a moment before starting another video.', 'resource-exhausted');
      tx.update(userRef, { lastAdStartAt: now });
      // expiresAt lets a Firestore TTL policy delete old sessions.
      tx.create(sessions.doc(sessionId), {
        uid: auth.uid, status: 'PENDING', platform, createdAt: now,
        expiresAt: new Date(now + 2 * 86400_000),
      });
      return { sessionId, coins: AD_REWARD.coins, remaining: status.remaining, ssv: platform !== 'web' && ssvRequired() };
    });
  });

  // The app reports the ad's reward. Grants, unless SSV is required for this
  // platform, in which case it reports whether AdMob's callback has arrived.
  const confirmAdReward = onCall(async (data, auth) => {
    const sessionId = typeof data.sessionId === 'string' ? data.sessionId : '';
    requireState(/^[a-f0-9]{32}$/.test(sessionId), 'Unknown reward.', 'invalid-argument');
    const sessionRef = sessions.doc(sessionId);
    const userRef = users.doc(auth.uid);
    return db.runTransaction(async tx => {
      const [sessionSnap, userSnap] = await tx.getAll(sessionRef, userRef);
      const session = sessionSnap.data();
      requireState(session && session.uid === auth.uid, 'Unknown reward.', 'not-found');
      const profile = userSnap.data();
      const now = Date.now();
      if (session.status === 'PENDING' && session.platform !== 'web' && ssvRequired()) {
        return { status: 'PENDING' };
      }
      requireState(session.platform !== 'web' || webAllowed(), 'This reward has expired.', 'failed-precondition');
      if (session.status === 'PENDING') {
        requireState(now - session.createdAt >= AD_REWARD.minWatchMs,
          'Watch the whole video to earn the reward.', 'failed-precondition');
      }
      return grantInTx(db, tx, { session, sessionRef, profile, userRef, now, source: 'APP' });
    });
  });

  // AdMob → us, after the player earned a reward. Configure this URL as the
  // ad unit's server-side verification callback in AdMob.
  const admobRewardCallback = functions.https.onRequest(async (req, res) => {
    const rawQuery = (req.originalUrl || req.url || '').split('?')[1] || '';
    // AdMob's "Verify URL" test sends no parameters.
    if (!rawQuery) return void res.status(200).send('ok');
    let params;
    try {
      const keyId = new URLSearchParams(rawQuery).get('key_id');
      params = verifySsvQuery(rawQuery, await verifierKeys(fetchImpl, Date.now(), keyId));
    } catch (error) {
      console.error('SSV keys unavailable', error);
      return void res.status(503).send('retry');
    }
    if (!params) return void res.status(400).send('bad signature');
    // Only our own rewarded units may credit coins.
    if (!allowedAdUnits().has(String(params.ad_unit || ''))) {
      console.warn('SSV from an unknown ad unit', params.ad_unit);
      return void res.status(200).send('ignored');
    }
    const sessionId = params.custom_data || '';
    const uid = params.user_id || '';
    if (!/^[a-f0-9]{32}$/.test(sessionId) || !uid) return void res.status(200).send('ignored');
    const sessionRef = sessions.doc(sessionId);
    const userRef = users.doc(uid);
    try {
      await db.runTransaction(async tx => {
        const [sessionSnap, userSnap] = await tx.getAll(sessionRef, userRef);
        const session = sessionSnap.data();
        if (!session || session.uid !== uid) return;
        grantInTx(db, tx, { session, sessionRef, profile: userSnap.data(), userRef, now: Date.now(), source: 'SSV' });
      });
    } catch (error) {
      // Over the limit or expired: AdMob must not retry, so still answer 200.
      if (!(error instanceof GameError)) {
        console.error('SSV grant failed', error);
        return void res.status(500).send('retry');
      }
    }
    res.status(200).send('ok');
  });

  return { getAdRewardStatus, startAdReward, confirmAdReward, admobRewardCallback };
}

module.exports = { createAdRewards, adRewardStatus, grantInTx, verifySsvQuery, verifierKeys, allowedAdUnits, AD_REWARD };
