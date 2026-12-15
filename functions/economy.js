const { createHash } = require('node:crypto');
const { getAuth } = require('firebase-admin/auth');
const { FieldValue } = require('firebase-admin/firestore');
const { GameError, requireState } = require('./engine/multiplayer');

// Match the level and reward policy displayed by the Flutter app.
const xpThresholds = [0, 100, 250, 450, 700, 1000, 1400, 1900, 2500, 3200,
  4000, 5000, 6200, 7600, 9200, 11000, 13200, 16000, 19500, 24000];
const tiers = ['Bronze', 'Silver', 'Gold', 'Platinum'];
const ranks = ['I', 'II', 'III', 'IV', 'V'];
const dailyRewards = [[100, 20], [150, 25], [200, 30], [250, 35], [300, 40], [400, 50], [750, 100]];
const achievements = [
  ['FIRST_GAME', 'gamesPlayed', 1, 100, 50],
  ['FIRST_WIN', 'gamesWon', 1, 200, 100],
  ['GAMES_PLAYED_10', 'gamesPlayed', 10, 300, 150],
  ['GAMES_PLAYED_25', 'gamesPlayed', 25, 500, 250],
  ['GAMES_PLAYED_50', 'gamesPlayed', 50, 1000, 500],
  ['GAMES_PLAYED_100', 'gamesPlayed', 100, 2000, 1000],
  ['FIRST_DECLARATION', 'successfulDeclarations', 1, 150, 75],
  ['DECLARATIONS_10', 'successfulDeclarations', 10, 500, 250],
  ['WIN_STREAK_3', 'currentStreak', 3, 400, 200],
  ['WIN_STREAK_5', 'currentStreak', 5, 1000, 500],
  ['HIGH_SCORE_MASTER', 'zeroPointWins', 1, 300, 150],
  ['REACH_SILVER', 'xp', 1000, 500, 300],
  ['REACH_GOLD', 'xp', 4000, 1000, 600],
  ['REACH_PLATINUM', 'xp', 11000, 2500, 1500],
];

function day(value) {
  const time = value?.toDate ? value.toDate() : new Date(value ?? NaN);
  return Number.isFinite(time.getTime()) ? time.toISOString().slice(0, 10) : null;
}

function rewardFor(profile, now) {
  const today = day(now);
  const yesterday = day(now - 86400000);
  const lastDay = day(profile.lastRewardDate);
  requireState(lastDay == null || lastDay < today, 'Daily reward already claimed.', 'already-exists');
  const priorStreak = Number.isInteger(profile.loginStreak) ? profile.loginStreak : 0;
  const streak = lastDay === yesterday ? Math.max(0, priorStreak) % dailyRewards.length + 1 : 1;
  const [coins, xp] = dailyRewards[streak - 1];
  return { today, streak, coins, xp };
}

function level(xp) {
  let index = xpThresholds.findLastIndex(threshold => threshold <= xp);
  index = Math.max(0, index);
  const tier = tiers[Math.floor(index / ranks.length)];
  return { levelIndex: index + 1, tier: tier.toUpperCase(), subLevel: `${tier} ${ranks[index % ranks.length]}` };
}

function walletEntry(db, tx, uid, profile, amount, id, type, referenceId, now, createdBy = 'system', reason = type) {
  const balanceBefore = profile.coins || 0;
  const balanceAfter = balanceBefore + amount;
  requireState(Number.isSafeInteger(balanceAfter) && balanceAfter >= 0, 'Insufficient virtual coins.');
  tx.create(db.collection('coinTransactions').doc(id), {
    transactionId: id, uid, amount, type, balanceBefore, balanceAfter, referenceId, reason,
    createdAt: new Date(now).toISOString(), createdBy,
  });
  Object.assign(profile, {
    coins: balanceAfter,
    lifetimeCoinsEarned: (profile.lifetimeCoinsEarned || 0) + Math.max(amount, 0),
    lifetimeCoinsSpent: (profile.lifetimeCoinsSpent || 0) + Math.max(-amount, 0),
  });
  return balanceAfter;
}

function writeXP(db, tx, userRef, profile, amount, now) {
  const xp = Math.max(0, (profile.xp || 0) + amount);
  const lifetimeXP = Math.max(0, (profile.lifetimeXP ?? profile.xp ?? 0) + amount);
  const info = level(xp);
  Object.assign(profile, { xp, lifetimeXP, currentTier: info.tier, currentLevel: info.subLevel, currentLevelIndex: info.levelIndex });
  tx.set(db.collection('playerProgress').doc(userRef.id), {
    uid: userRef.id, xp, lifetimeXP, ...info, updatedAt: new Date(now).toISOString(),
  }, { merge: true });
}

function grantAchievement(db, tx, userRef, profile, definition, previous, now, admin = null) {
  const [id, , target, coins, xp] = definition;
  if (previous?.rewardClaimed === true) return 0;
  if (coins) walletEntry(db, tx, userRef.id, profile, coins, `achievement_${userRef.id}_${id}`,
    admin ? 'ADMIN_ACHIEVEMENT_REWARD' : 'ACHIEVEMENT_REWARD', id, now, admin?.uid);
  tx.set(userRef.collection('achievements').doc(id), {
    achievementId: id, progress: target, target, completed: true, rewardClaimed: true,
    completedAt: new Date(now).toISOString(), ...(admin ? { grantedByAdmin: admin.token.email || admin.uid } : {}),
  });
  return xp;
}

function recordMatch(db, tx, userRef, profile, savedAchievements, game, now) {
  const won = game.winnerPlayerId === userRef.id;
  const score = game.finalResults.find(result => result.uid === userRef.id)?.score || 0;
  const successful = game.roundHistory.filter(round => round.declaringUid === userRef.id).length;
  const failed = game.players.find(player => player.uid === userRef.id)?.failedDeclarations || 0;
  const stat = key => profile[key] ?? profile.stats?.[key] ?? 0;
  const today = day(now);
  const currentStreak = won ? stat('currentStreak') + 1 : 0;
  const next = {
    gamesPlayed: stat('gamesPlayed') + 1, gamesWon: stat('gamesWon') + Number(won),
    gamesLost: stat('gamesLost') + Number(!won), totalScore: stat('totalScore') + score,
    highestScore: Math.max(stat('highestScore'), score), currentStreak,
    bestWinStreak: Math.max(stat('bestWinStreak'), currentStreak),
    successfulDeclarations: stat('successfulDeclarations') + successful,
    failedDeclarations: stat('failedDeclarations') + failed,
    declarations: stat('successfulDeclarations') + successful + stat('failedDeclarations') + failed,
    zeroPointWins: stat('zeroPointWins') + Number(won && score === 0),
    challengeDate: today, challengeWins: (profile.challengeDate === today ? profile.challengeWins || 0 : 0) + Number(won),
  };
  const xp = 25 + (won ? 75 : 0) + (successful ? 30 : 0);
  const measures = { ...next, xp: (profile.xp || 0) + xp };
  let bonus = 0;
  for (const def of achievements) {
    const [id, metric, target] = def;
    const previous = savedAchievements.get(id);
    if (previous?.rewardClaimed === true) continue;
    const progress = measures[metric] || 0;
    if (progress >= target) bonus += grantAchievement(db, tx, userRef, profile, def, previous, now);
    else if (progress > (previous?.progress || 0)) {
      tx.set(userRef.collection('achievements').doc(id), {
        achievementId: id, target, progress, completed: false, rewardClaimed: false,
      });
    }
  }
  writeXP(db, tx, userRef, profile, xp + bonus, now);
  Object.assign(profile, next);
  const started = game.startedAt?.toMillis ? game.startedAt.toMillis() : Date.parse(game.startedAt || game.createdAt);
  tx.set(db.collection('playerStats').doc(userRef.id), {
    uid: userRef.id, ...next, totalCoinsEarned: profile.lifetimeCoinsEarned || 0,
    totalCoinsSpent: profile.lifetimeCoinsSpent || 0, averageScore: next.totalScore / next.gamesPlayed,
    averageDurationSeconds: Number.isFinite(started) ? Math.max(0, Math.round((now - started) / 1000)) : 0,
  }, { merge: true });
}

// Deleted accounts are remembered only by a hash of their email so that deleting and
// re-creating an account does not grant the welcome bonus again.
const emailKey = email => createHash('sha256').update(String(email).trim().toLowerCase()).digest('hex');

function createAccounts(functions, db, adminEmails) {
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

  const users = db.collection('users');
  const text = (value, max) => typeof value === 'string' ? value.trim().slice(0, max) : '';

  const createUserAccount = onCall(async (data, auth) => {
    requireState(auth.token.email_verified === true && typeof auth.token.email === 'string',
      'A verified sign-in is required to complete a profile.', 'permission-denied');
    const name = text(data.name, 60);
    const birth = text(data.dateOfBirth, 10);
    const country = text(data.country, 60);
    requireState(name && birth && country, 'Name, date of birth and country are required.', 'invalid-argument');
    const ref = users.doc(auth.uid);
    return db.runTransaction(async tx => {
      const [snap, tombstone] = await tx.getAll(ref, db.collection('deletedAccounts').doc(emailKey(auth.token.email)));
      const profile = snap.data() || {};
      const role = isAdmin(auth.token) ? 'ADMIN' : 'PLAYER';
      if (profile.isProfileComplete === true && profile.isGuest !== true) {
        if (profile.role !== role) tx.update(ref, { role });
        return { success: true, coins: profile.coins || 0, role, initialRewardGranted: false };
      }
      const now = Date.now();
      const grant = !tombstone.exists && !profile.initialRewardGranted && !(profile.lifetimeCoinsEarned > 0);
      if (grant) walletEntry(db, tx, auth.uid, profile, 5000, `signup_${auth.uid}`,
        'INITIAL_ACCOUNT_REWARD', 'welcome_bonus', now);
      Object.assign(profile, {
        uid: auth.uid, name, displayName: name, role, isGuest: false, isProfileComplete: true,
        initialRewardGranted: true, email: auth.token.email.toLowerCase(), dateOfBirth: birth, country,
        photoURL: text(data.photoURL || auth.token.picture, 65536), accountStatus: profile.accountStatus || 'ACTIVE',
        createdAt: profile.createdAt || new Date(now).toISOString(), updatedAt: new Date(now).toISOString(),
      });
      writeXP(db, tx, ref, profile, 0, now);
      tx.set(ref, profile);
      return { success: true, coins: profile.coins || 0, role, initialRewardGranted: grant };
    });
  });

  const claimDailyReward = onCall(async (_, auth) => db.runTransaction(async tx => {
    const ref = users.doc(auth.uid);
    const profile = (await tx.get(ref)).data();
    requireState(profile && profile.isGuest !== true && auth.token.email_verified === true &&
      !['BLOCKED', 'SUSPENDED'].includes(profile.accountStatus), 'This profile is not eligible for rewards.', 'permission-denied');
    const now = Date.now();
    const { today, streak, coins, xp } = rewardFor(profile, now);
    const balance = walletEntry(db, tx, auth.uid, profile, coins, `daily_${auth.uid}_${today}`,
      'DAILY_LOGIN_REWARD', today, now);
    writeXP(db, tx, ref, profile, xp, now);
    Object.assign(profile, { lastRewardDate: today, loginStreak: streak, updatedAt: new Date(now).toISOString() });
    tx.set(ref, profile);
    return { success: true, day: streak, coins, xp, coinsEarned: coins, xpEarned: xp, newBalance: balance };
  }));

  const claimDailyChallenge = onCall(async (_, auth) => db.runTransaction(async tx => {
    const ref = users.doc(auth.uid);
    const profile = (await tx.get(ref)).data();
    const now = Date.now();
    const today = day(now);
    requireState(profile && profile.isGuest !== true && auth.token.email_verified === true &&
      !['BLOCKED', 'SUSPENDED'].includes(profile.accountStatus) &&
      profile.challengeDate === today && profile.challengeWins >= 2, 'Win two multiplayer matches to claim this reward.');
    if (profile.lastChallengeClaimDate === today) return { newBalance: profile.coins || 0 };
    const newBalance = walletEntry(db, tx, auth.uid, profile, 250, `challenge_${auth.uid}_${today}`,
      'DAILY_CHALLENGE', today, now);
    tx.set(ref, { ...profile, lastChallengeClaimDate: today });
    return { newBalance };
  }));

  const adminAdjustCoins = onCall(async (data, auth) => {
    const target = text(data.targetUid, 128);
    const reason = text(data.reason, 300);
    const amount = Number(data.amount);
    requireState(/^[\w-]+$/.test(target) && reason && Number.isSafeInteger(amount) &&
      amount !== 0 && Math.abs(amount) <= 1000000, 'A target, an amount and an audit reason are required.', 'invalid-argument');
    const ref = users.doc(target);
    const audit = db.collection('adminAuditLogs').doc();
    return db.runTransaction(async tx => {
      const profile = (await tx.get(ref)).data();
      requireState(profile, 'User not found.', 'not-found');
      const now = Date.now();
      const balanceBefore = profile.coins || 0;
      const type = amount > 0 ? 'ADMIN_CREDIT' : 'ADMIN_DEBIT';
      const newBalance = walletEntry(db, tx, target, profile, amount, `admin_${audit.id}`, type, audit.id, now, auth.uid, reason);
      tx.set(ref, profile);
      tx.create(audit, {
        auditId: audit.id, adminUid: auth.uid, adminEmail: auth.token.email || '', targetUid: target,
        action: type, amount, balanceBefore, balanceAfter: newBalance, reason, timestamp: new Date(now).toISOString(),
      });
      return { success: true, newBalance };
    });
  }, true);

  const adminGrantAchievement = onCall(async (data, auth) => {
    const target = text(data.targetUid, 128);
    const reason = text(data.reason, 300);
    const def = achievements.find(entry => entry[0] === data.achievementId);
    requireState(/^[\w-]+$/.test(target) && reason && def, 'A target, achievement and reason are required.', 'invalid-argument');
    const ref = users.doc(target);
    const audit = db.collection('adminAuditLogs').doc();
    return db.runTransaction(async tx => {
      const [user, previous] = await tx.getAll(ref, ref.collection('achievements').doc(def[0]));
      requireState(user.exists, 'User not found.', 'not-found');
      if (previous.data()?.rewardClaimed === true) return { alreadyGranted: true };
      const profile = user.data();
      const now = Date.now();
      const xp = grantAchievement(db, tx, ref, profile, def, previous.data(), now, auth);
      writeXP(db, tx, ref, profile, xp, now);
      tx.set(ref, profile);
      tx.create(audit, {
        auditId: audit.id, adminUid: auth.uid, adminEmail: auth.token.email || '', targetUid: target,
        action: 'ACHIEVEMENT_UNLOCK', reason, metadata: { achievementId: def[0], coinReward: def[3], xpReward: xp },
        timestamp: new Date(now).toISOString(),
      });
      return { success: true };
    });
  }, true);

  function adminProfileAction(action) {
    return onCall(async (data, auth) => {
      const target = text(data.targetUid, 128);
      const reason = text(data.reason, 300);
      requireState(/^[\w-]+$/.test(target) && reason, 'A target and an audit reason are required.', 'invalid-argument');
      const ref = users.doc(target);
      const audit = db.collection('adminAuditLogs').doc();
      return db.runTransaction(async tx => {
        const profile = (await tx.get(ref)).data();
        requireState(profile, 'User not found.', 'not-found');
        const now = Date.now();
        let details;
        if (action === 'XP_GRANT') {
          const amount = Number(data.amount);
          requireState(Number.isSafeInteger(amount) && amount !== 0 && Math.abs(amount) <= 1000000,
            'A nonzero XP adjustment is required.', 'invalid-argument');
          const balanceBefore = profile.xp || 0;
          writeXP(db, tx, ref, profile, amount, now);
          details = { amount, balanceBefore, balanceAfter: profile.xp };
        } else {
          const newStatus = data.newStatus;
          requireState(['ACTIVE', 'SUSPENDED', 'BLOCKED'].includes(newStatus), 'Invalid account status.', 'invalid-argument');
          details = { oldStatus: profile.accountStatus || 'ACTIVE', newStatus, targetEmail: profile.email || '' };
          profile.accountStatus = newStatus;
        }
        const timestamp = new Date(now).toISOString();
        tx.set(ref, { ...profile, updatedAt: timestamp });
        tx.create(audit, {
          auditId: audit.id, adminUid: auth.uid, adminEmail: auth.token.email || '', targetUid: target,
          action, reason, timestamp, ...details,
        });
        return { success: true };
      });
    }, true);
  }

  // Google Play requires in-app account deletion. Removes the profile, stats, progress,
  // achievements, request receipts and wallet ledger, then the Firebase Auth user.
  // Finished game records keep only the opaque uid inside playerUids.
  const deleteAccount = onCall(async (_, auth) => {
    // Refuse while the player is in a running match or seated in a lobby (their entry fee and
    // seat would be orphaned). Check, block new joins with DELETING, then check again so a join
    // that raced the first check is still caught.
    const assertNotPlaying = async () => {
      const running = await db.collection('games').where('playerUids', 'array-contains', auth.uid)
        .where('status', 'in', ['IN_PROGRESS', 'DECLARING', 'ROUND_OVER']).limit(1).get();
      requireState(running.empty, 'Finish or leave your current match before deleting your account.');
      const seats = await db.collectionGroup('players').where('uid', '==', auth.uid).get();
      for (const seat of seats.docs) {
        if (seat.data().seated === false || seat.ref.parent.parent?.parent?.id !== 'tables') continue;
        const table = (await seat.ref.parent.parent.get()).data();
        requireState(!['WAITING', 'PLAYING'].includes(table?.status) || !table.players?.some(entry => entry.uid === auth.uid),
          'Leave your table before deleting your account.');
      }
    };
    await assertNotPlaying();
    const profileRef = users.doc(auth.uid);
    const previousStatus = await db.runTransaction(async tx => {
      const profile = await tx.get(profileRef);
      if (!profile.exists) return null;
      tx.update(profileRef, { accountStatus: 'DELETING' });
      return profile.data().accountStatus ?? null;
    });
    const revert = () => db.runTransaction(async tx => {
      // Undo DELETING only if nothing (e.g. an admin) changed the status since.
      const profile = await tx.get(profileRef);
      if (profile.exists && profile.data().accountStatus === 'DELETING') {
        tx.update(profileRef, { accountStatus: previousStatus ?? FieldValue.delete() });
      }
    }).catch(error => console.error('Could not revert DELETING', auth.uid, error));
    try {
      await assertNotPlaying();
    } catch (error) {
      await revert();
      throw error;
    }
    try {
    const ledger = await db.collection('coinTransactions').where('uid', '==', auth.uid).get();
    const writer = db.bulkWriter();
    for (const doc of ledger.docs) writer.delete(doc.ref);
    await writer.close();
    await db.recursiveDelete(users.doc(auth.uid));
    await Promise.all([
      db.collection('playerStats').doc(auth.uid).delete(),
      db.collection('playerProgress').doc(auth.uid).delete(),
    ]);
    if (typeof auth.token.email === 'string' && auth.token.email) {
      await db.collection('deletedAccounts').doc(emailKey(auth.token.email)).set({ deletedAt: new Date().toISOString() });
    }
    await db.collection('adminAuditLogs').add({
      action: 'ACCOUNT_DELETED', targetUid: auth.uid, adminUid: auth.uid,
      reason: 'Self-service deletion', timestamp: new Date().toISOString(),
    });
      try {
        await getAuth().deleteUser(auth.uid);
      } catch (error) {
        if (error.code !== 'auth/user-not-found') throw error;
      }
    } catch (error) {
      await revert();
      throw error;
    }
    return { success: true };
  });

  return { createUserAccount, claimDailyReward, deleteAccount, claimDailyChallenge, adminAdjustCoins, adminGrantAchievement,
    adminSetAccountStatus: adminProfileAction('STATUS_CHANGE'), adminGrantXP: adminProfileAction('XP_GRANT'),
    checkAdminAccess: onCall((_, auth) => ({ isAdmin: isAdmin(auth.token) })) };
}

module.exports = { createAccounts, walletEntry, recordMatch, rewardFor };
