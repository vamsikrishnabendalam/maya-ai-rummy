# Maya AI Rummy: QA test strategy and results

Run date: 10 December 2026, on commit `01a262d` plus the uncommitted release fixes (signing, AdMob, account deletion).

## 1. Strategy

The game was tested in four layers. Each layer covers what the one below it can't.

| Layer | What it proves | Tool | Where |
|---|---|---|---|
| 1. Rules engines (unit) | Sequences, sets, jokers, scoring, deck building | Existing `dart test` and `node --test` suites | `packages/*/test`, `functions/test/*.test.js` |
| 2. Server game simulation | The real multiplayer server engine plays complete matches correctly for every table configuration | New `functions/test/game_matrix.sim.js` | Node, against `functions/engine/multiplayer.js` |
| 3. App UI matrix | Every screen size, theme, mode, joker mode, player count and avatar renders without layout errors, and gameplay through the app keeps cards and scores correct | New `apps/mobile/test/qa_matrix_test.dart` | Flutter widget tests (Maya engine plus the app's offline multiplayer service) |
| 4. Live exploratory | Real rendering, real fonts, button behaviour, timers, dialogs | Web release build in a browser at desktop and phone sizes | `flutter build web` + local server |

**Invariants checked after every simulated action (layers 2 and 3):**

- No card is duplicated, lost or invented. Every physical card is in exactly one place: a hand, the open pile, the closed deck, the joker slot or the finish slot.
- Hand sizes: 13 between turns, 14 only for the player who has drawn. Each player's displayed card count matches their real hand.
- The closed-deck counter matches the real deck.
- The current player is always an active (not dropped or eliminated) player, and the turn moves to the next seat.
- Scoring:
  - The round winner scores 0.
  - First drop costs 20 and middle drop 40.
  - A wrong show costs 80, and losers are capped at 80.
  - Cumulative score equals the previous total plus this round.
- Pool elimination happens exactly at 101 or 201. Best of 2 Deals ends after round 2. The match winner is the lowest score among players not eliminated.
- Illegal moves are rejected and leave the game state untouched: playing out of turn, discarding before drawing, discarding the card just taken from the open pile.
- On screen, the hand the player sees always matches the engine's hand.

## 2. Games to be played (test matrix)

### 2a. Multiplayer: server engine (400 matches)

5 player counts × 4 game modes × 2 joker modes × 2 timer settings = **80 configurations, 5 full matches each.**

| Dimension | Values |
|---|---|
| Players | 2, 3, 4, 5, 6 (one 54-card deck for 2 players, two decks for 3–6) |
| Game mode | Points Rummy, Pool 101, Pool 201, Best of 2 Deals |
| Joker | Open, Closed (including "open closed joker after pure sequence") |
| Turn timer | Off, 30 s |

Events injected at random into these matches:

- Draws from the open pile and from the closed deck; valid declarations proved by an exact solver; deliberately wrong shows.
- First and middle drops; turn timeouts, including three missed turns.
- Network disconnects (3-minute lease expiry).
- Opponents who submit their hand late or never.
- Host removes a player; host ends the match; the closed deck runs out and is reshuffled.
- About 14,000 illegal-move probes.

### 2b. Maya AI: app (140 games + 7 flow tests)

7 screen sizes × 2 themes × 5 game modes × 2 joker modes = **140 configurations.** Each deals a game, plays up to 8 full human-and-Maya turns through the app, then finishes the round by submitting your hand if Maya declared, or dropping otherwise.

| Dimension | Values |
|---|---|
| Screen | Desktop 1920×1080, laptop 1366×768, tablet 1024×768, phone landscape 915×412 / 844×390 / 667×375, phone portrait 390×844 |
| Theme | Royal Hall, Classic Felt |
| Mode | Points Rummy, Pool 101, Pool 201, Pool 301, Best of 2 Deals |
| Joker | Open, Closed |

Flow tests:

- One per mode, dropping each round until the match ends; checks penalties, elimination and round counts.
- One for a middle drop plus turn-timer expiry.

### 2c. Multiplayer: app UI (70 games)

5 player counts × 2 themes × 7 screen sizes = **70 configurations.** Each seats the players and starts a match, then checks the background, seats and hand. It then plays two full rotations of draws and discards. Finally every opponent drops, and it checks the VICTORY screen and final results.

### 2d. Avatars (all 45 + edge cases)

- All 45 catalog avatars (1 default, 18 female, 26 male): the full image and thumbnail exist and load, and every ID is unique and can be looked up.
- Every avatar seated at a 6-player table on desktop and on a phone (10 tables of 5 opponents, two screen sizes).
- Custom-photo edge cases:
  - a valid uploaded photo;
  - a photo cut to 2,048 characters, which is what the server does;
  - an unknown avatar ID;
  - no photo at all.

### 2e. Live browser checks (web release build)

- **Desktop 1920×1080:** home screen; Maya game start; draw and discard; Maya's reply; action logs.
- **Phone 844×390:** Maya table; turn-timer expiry; Drop after drawing; game menu; theme switch to Classic Felt.
- **Tablet 1024×768:** Maya table header.
- **Phone 667×375:** home screen.
- **Laptop 1366×768:** multiplayer hub (create-table form).
- **Phone and desktop:** 6-player table preview.

Not done live: creating real multiplayer tables. That would write to the production Firebase project. Layers 2 and 3 cover it.

## 3. Results

| Suite | Result |
|---|---|
| Rules engine: game-engine (49), ai-engine (9), server rules (11) | All pass |
| Server simulation: 400 matches, 1,243 rounds, 20,287 turns, 62,929 actions | **0 invariant failures** |
| Existing app tests (84) | All pass |
| New app matrix (`qa_matrix_test.dart`): 239 tests | **210 pass, 29 fail.** All 29 are layout bugs #3 and #16 below. Every multiplayer (70), avatar (25) and flow (6) test passes, and card conservation held in every game. |
| Live browser checks | 6 issues found (see below) |

Server simulation coverage:

- 1,108 valid declarations and 181 wrong shows.
- 211 drops (89 first, 122 middle).
- 311 timeouts, including 5 three-miss eliminations.
- 35 disconnect eliminations.
- 1,270 closed-joker unlocks.
- 2,139 submissions, plus 407 deliberately missed.
- 14 host removals and 11 host cancellations.
- 2 deck reshuffles.
- 14,176 illegal moves, all rejected with no state change.

Every one of the 80 configurations completed all its matches.

## 4. Issues found

Severity: **Blocker** = fix before Play release · **High** = players will notice · **Medium** · **Low**.

| # | Severity | Area | Issue | Where |
|---|---|---|---|---|
| 1 | **Blocker** | Avatars | The default avatar ("Royal Blue Mascot") is **Doraemon**, a copyrighted, trademarked character. Every player without a photo, and every preview table, shows it. Expect Play Store IP takedowns and AdMob policy strikes. Replace it with original art. | `assets/avatars/default_avatar*.webp`, `avatar_catalog.dart:20` |
| 2 | **High** | Maya rules | **You can drop after drawing.** The Drop button stays active once you hold 14 cards. Confirming it ends the round with a 40-point "middle drop", which lets you escape a bad draw. The multiplayer server correctly rejects this ("Drop before drawing"). Fix: add `!isDrawPhase` to the guard and disable the button. | `game_provider.dart:1379`, `game_table_screen.dart:1282` |
| 3 | **High** | Maya UI, tablet | At 1024 px wide (iPad landscape, small laptops), the centred "Your Turn" banner covers the **JOKER** badge (the wild joker can't be seen) and collides with the Scorecard button. Reproduced in all 20 tablet configurations and in the real browser. | `game_table_screen.dart:2775` |
| 4 | **High** | Home, phones | On a landscape phone (how the Android app always runs), the home screen shows only the logo and robot. **"Play with Maya" is below the fold** and needs a scroll. | `home_screen.dart` mobile layout |
| 5 | Medium | Multiplayer scores | In Pool games, a player who drops mid-round has their running total replaced by the drop penalty until the round settles. Example: 20 points, then drops for 40, shows "40 pts" instead of 60. The scoreboard reads `player.score`. | `functions/engine/multiplayer.js` `dropGame` / `WRONG_SHOW` set `player.score = penalty` |
| 6 | Medium | Avatars | Custom photos are cut to 2,048 characters on the server, so opponents see a broken image. Handled without a crash; confirmed by an edge-case test. | `functions/multiplayer.js:56` |
| 7 | Medium | Timers | The turn timer keeps running while the game menu, theme picker or settings are open. Players time out while reading. | `game_table_screen.dart` |
| 8 | Medium | Rules consistency | A timeout plays out differently in each mode. Maya auto-draws and restarts the clock for the discard. The multiplayer server moves a closed-deck card straight to the open pile (gifting it to the next player) and skips the turn. Pick one rule. | `game_provider.dart`, `functions/engine/multiplayer.js` `tick` |
| 9 | Low | Maya UI | The Drop button reads "Drop (40)" right after your first draw. Same root cause as #2. | `game_provider.dart:277` |
| 10 | Low | Fair play | The server's first shuffle uses `Math.random()`, but Settings advertises a "cryptographically secure shuffle". The reshuffle already uses `crypto.randomInt`. Use it for the deal too. | `functions/engine/rummyRules.js:83` |
| 11 | Low | Rules | Best of 2 Deals ties are broken by seat order, so the host's side wins ties. Consider a draw or a third deal. | `functions/engine/multiplayer.js` `settleRound` |
| 12 | Low | Maya UI | The Maya table header says "6-MAX" for a two-player game. | `game_table_screen.dart` header |
| 13 | Low | Modes | Pool 301 is offered against Maya but not in multiplayer (the server rejects it). The Maya engine also labels Pool 301 games as Pool 201 internally. | `game_provider.dart:670`, `functions/multiplayer.js:7` |
| 14 | Low | Production | Preview routes (`/multiplayer-2p-preview` to `/multiplayer-6p-preview`) ship in the live app with fake players. | `app_router.dart:60-76` |
| 15 | Low | Size | 12 unused PNG table backgrounds (about 32 MB) are bundled next to their WebP replacements. Delete them to shrink the APK by a third. | `apps/mobile/assets/images/*.png` |
| 16 | Medium | Maya UI, portrait | In closed-joker games, the joker-reveal overlay overflows by 115 px on a 390 px-wide portrait screen. This affects phone browsers on the web version; the Android app is locked to landscape. 9 configurations. | `secret_joker_reveal_overlay.dart:222` |

## 5. Fixes applied (10 December 2026)

| # | Fix | Verified by |
|---|---|---|
| 2, 9 | Drop is allowed only before drawing (`canHumanDrop`); the button greys out after a draw. | `test/maya_rule_fixes_test.dart`, browser |
| 3, 12 | Maya header is one row: the status message gets only the space between the left and right groups and truncates; full-size header from 1200 px wide; "6-MAX" badge removed. | 20 tablet matrix cases, browser at 1024 and 1920 |
| 16 | Joker-reveal banner title scales down to fit narrow screens. | 9 portrait matrix cases |
| 4 | New two-column home layout for landscape phones with "Play with Maya" at the top. | Browser at 844×390 |
| 7 | The turn clock pauses whenever any dialog or menu covers the table and resumes with the same time left. | `test/maya_rule_fixes_test.dart`, browser |

## 6. Server fixes and retest (14 December 2026)

| Area | Fix |
|---|---|
| S1 | The host can cancel a coin match only before the first move; everyone gets 0, so no coins move. |
| S2, S4 | A new server `leaveGame` forfeits the leaver. Their extra card goes back to the open pile, and the turn or round moves on. A coin match left in its first 10 s, before any draw, is cancelled instead. |
| S3 | Tables with no turn limit still time out an idle turn after 120 s. |
| S6 | An account can't be deleted mid-match or while seated. A failed delete restores the account. |
| S8 | Client ticks that have nothing to do skip the transaction. |
| S10 | Failed scheduled ticks back off without a transaction race. Stale lobby seats (no ping for 5 min) are swept. |
| Critic pass 2 | H1, H2, M1, M2, L1, L2, L3 and L5 fixed (see `QA_TRACKER.md`). |

| Check | Result |
|---|---|
| `npm test` (functions) | 18/18 |
| Engine simulator | 640 matches, 0 failures |
| Race simulator, seeds 1–120 | 0 failures |
| Live bots on emulators | 44/44 matches, 0 failures (9,604 actions) |
| Flutter suite | 336/336 |

Deploy `firestore.indexes.json` (`firebase deploy --only firestore:indexes`) before the functions.

## 7. How to re-run

```powershell
cd functions; node test/game_matrix.sim.js 5 sim_report.json
```

```powershell
cd apps/mobile; flutter test test/qa_matrix_test.dart
```

Live bots (start the emulators first, demo project only):

```powershell
cd functions; node test/live_bots.emu.js
```

Race simulator:

```powershell
cd functions; node test/race.sim.js 60 1
```

Replay one failing server match exactly:

```powershell
cd functions; $env:REPLAY='{"players":2,"mode":"Pool 101","joker":"CLOSED","timer":0}'; $env:REPLAY_SEED='1006'; node test/game_matrix.sim.js
```

Add `--dart-define=QA_VERBOSE=true` to the Flutter run to print the widget responsible for any layout error.
