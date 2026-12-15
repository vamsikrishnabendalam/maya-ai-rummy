'use strict';

const test = require('node:test');
const assert = require('node:assert');
const { voiceRefusal, voicePass, roomName } = require('../voice');

const table = (status, players) => ({ status, players });
const seat = (uid, extra = {}) => ({ uid, displayName: uid.toUpperCase(), ...extra });

test('seated players at an active table may talk', () => {
  assert.strictEqual(voiceRefusal(table('PLAYING', [seat('a'), seat('b')]), {}, 'a'), null);
  assert.strictEqual(voiceRefusal(table('WAITING', [seat('a')]), null, 'a'), null);
});

test('voice is refused to anyone not seated, or at a closed table', () => {
  assert.match(voiceRefusal(null, {}, 'a'), /no longer exists/);
  assert.match(voiceRefusal(table('PLAYING', [seat('b')]), {}, 'a'), /Only seated players/);
  assert.match(voiceRefusal(table('FINISHED', [seat('a')]), {}, 'a'), /only open/);
  assert.match(voiceRefusal(table('PLAYING', [seat('a', { forfeited: true })]), {}, 'a'), /left this table/);
});

test('blocked accounts and players with voice turned off are refused', () => {
  for (const accountStatus of ['SUSPENDED', 'BLOCKED', 'DELETING']) {
    assert.match(voiceRefusal(table('PLAYING', [seat('a')]), { accountStatus }, 'a'), /cannot use voice/);
  }
  assert.match(voiceRefusal(table('PLAYING', [seat('a')]), { voiceChatBlocked: true }, 'a'), /turned off/);
});

test('the pass is for this table only, audio only, and expires', async () => {
  const pass = await voicePass({
    uid: 'a', name: 'Asha', tableId: 'T1', url: 'wss://example.livekit.cloud',
    apiKey: 'key', apiSecret: 'secret-secret-secret-secret-secret-1',
  });
  assert.strictEqual(pass.room, roomName('T1'));
  assert.strictEqual(pass.url, 'wss://example.livekit.cloud');
  const claims = JSON.parse(Buffer.from(pass.token.split('.')[1], 'base64url').toString());
  assert.strictEqual(claims.sub, 'a');
  assert.strictEqual(claims.video.room, 'table_T1');
  assert.strictEqual(claims.video.roomJoin, true);
  assert.strictEqual(claims.video.canPublishData, false);
  assert.deepStrictEqual(claims.video.canPublishSources.map(String).map(s => s.toLowerCase()), ['microphone']);
  assert.ok(claims.exp - claims.nbf <= 2 * 60 * 60 + 5);
});
