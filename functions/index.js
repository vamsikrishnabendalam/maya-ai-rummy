const functions = require('firebase-functions');
const admin = require('firebase-admin');
const { createMultiplayer } = require('./multiplayer');
const { createAccounts } = require('./economy');
const { createVoice } = require('./voice');
const { createAdRewards } = require('./adRewards');
const { createPremium } = require('./premium');

admin.initializeApp();
const db = admin.firestore();

// Whitelist of authoritative administrator email addresses
const ADMIN_EMAILS = [
  'dev@mayarummy.cwards.com',
  'admin@mayarummy.cwards.com',
  'vamsi@mayarummy.cwards.com',
  'bhavakrishnavamsi@gmail.com',
];

Object.assign(exports, createMultiplayer(functions, db));

Object.assign(exports, createAccounts(functions, db, ADMIN_EMAILS));
Object.assign(exports, createVoice(functions, db));
Object.assign(exports, createAdRewards(functions, db));
Object.assign(exports, createPremium(functions, db, ADMIN_EMAILS));
