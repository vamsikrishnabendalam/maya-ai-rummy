'use strict';

// Voice chat at multiplayer tables (voice only, no video).
//
// Calls run on LiveKit. This function is the gatekeeper: it hands a
// short-lived, audio-only pass for a table's room to a signed-in player who is
// seated at that table, and to nobody else. The LiveKit keys live in Secret
// Manager:
//   firebase functions:secrets:set LIVEKIT_URL
//   firebase functions:secrets:set LIVEKIT_API_KEY
//   firebase functions:secrets:set LIVEKIT_API_SECRET


const VOICE_SECRETS = ['LIVEKIT_URL', 'LIVEKIT_API_KEY', 'LIVEKIT_API_SECRET'];
const TOKEN_TTL_SECONDS = 2 * 60 * 60;
const VOICE_STATUSES = new Set(['WAITING', 'PLAYING']);
const BLOCKED_ACCOUNTS = new Set(['SUSPENDED', 'BLOCKED', 'DELETING']);

function roomName(tableId) {
  return `table_${tableId}`;
}

/**
 * Decides whether [uid] may talk at [table]. Returns an error message, or
 * null when allowed. Pure, so it is unit-tested without Firestore.
 */
function voiceRefusal(table, profile, uid) {
  if (!table) return 'This table no longer exists.';
  if (!VOICE_STATUSES.has(table.status)) return 'Voice chat is only open while the table is active.';
  const seat = (table.players || []).find(entry => entry.uid === uid);
  if (!seat) return 'Only seated players can join the table voice chat.';
  if (seat.forfeited || seat.status === 'LEFT') return 'You have left this table.';
  if (profile && BLOCKED_ACCOUNTS.has(profile.accountStatus)) return 'This account cannot use voice chat.';
  if (profile && profile.voiceChatBlocked === true) return 'Voice chat is turned off for this account.';
  return null;
}

async function voicePass({ uid, name, tableId, url, apiKey, apiSecret }) {
  // Loaded on first use so the other functions don't pay for it at cold start.
  const { AccessToken, TrackSource } = require('livekit-server-sdk');
  const token = new AccessToken(apiKey, apiSecret, {
    identity: uid,
    name: name || 'Player',
    ttl: TOKEN_TTL_SECONDS,
  });
  token.addGrant({
    roomJoin: true,
    room: roomName(tableId),
    canPublish: true,
    canSubscribe: true,
    canPublishData: false,
    canPublishSources: [TrackSource.MICROPHONE], // audio only
  });
  return { url, token: await token.toJwt(), room: roomName(tableId) };
}

function createVoice(functions, db) {
  const getVoiceToken = functions
    .runWith({ secrets: VOICE_SECRETS })
    .https.onCall(async (input, context) => {
      if (!context.auth) throw new functions.https.HttpsError('unauthenticated', 'Sign in to use voice chat.');
      const tableId = input && input.tableId;
      if (typeof tableId !== 'string' || !/^[\w-]{1,128}$/.test(tableId)) {
        throw new functions.https.HttpsError('invalid-argument', 'Invalid table ID.');
      }
      const url = process.env.LIVEKIT_URL;
      const apiKey = process.env.LIVEKIT_API_KEY;
      const apiSecret = process.env.LIVEKIT_API_SECRET;
      if (!url || !apiKey || !apiSecret) {
        throw new functions.https.HttpsError('failed-precondition', 'Voice chat is not set up yet.');
      }
      const uid = context.auth.uid;
      const [tableDoc, profileDoc] = await Promise.all([
        db.collection('tables').doc(tableId).get(),
        db.collection('users').doc(uid).get(),
      ]);
      const table = tableDoc.exists ? tableDoc.data() : null;
      const profile = profileDoc.exists ? profileDoc.data() : null;
      const refusal = voiceRefusal(table, profile, uid);
      if (refusal) throw new functions.https.HttpsError('permission-denied', refusal);
      const seat = table.players.find(entry => entry.uid === uid);
      return voicePass({ uid, name: seat.displayName, tableId, url, apiKey, apiSecret });
    });
  return { getVoiceToken };
}

module.exports = { createVoice, voiceRefusal, voicePass, roomName };
