# QA tracker: beta hardening cycle

This file holds the state of the work, so a new session can pick it up from here. Update it after every step.

Cycle: **test → find bugs → plan fixes → implement → critic review → retest → finalize.**

## Status

| Step | State | Notes |
|---|---|---|
| 0. First QA pass and 5 fixes | Done | See `QA_TEST_REPORT.md`. 326/326 app tests pass |
| 1. Default avatar options | Waiting on user | 6 original designs (crown, tiger, ace, peacock, elephant, lotus) in `apps/mobile/assets/avatars/candidates/` (800px + 200px thumb WebP, SVG sources in `src/`, preview `_preview_sheet.png`). After the pick: copy over `default_avatar*.webp`, rename "Royal Blue Mascot" in `avatar_catalog.dart`, delete `candidates/` |
| 2. Parallel audits (agents) | Done | A: server races and deadlocks · B: client races, timers, async · C: UI and UX, readability, ad space · D: concurrent-client race simulator |
| 3. Live games | Done (live run 2: 44/44, 0 failures) | Java 21 and firebase-tools installed. Emulators: `firebase emulators:start --only auth,firestore,functions --project demo-maya-rummy` (needs `C:/Program Files/Eclipse Adoptium/jdk-21.0.13.10002-hotspot/bin` on PATH). Live driver `functions/test/live_bots.emu.js` (44 matches: 2–6p × 4 modes × 2 jokers + idle/host-remove/missing-submit chaos; checks cards, turns, coin ledger, deadlocks). Smoke test: 2/2 ok. A full run was in progress when the session paused; re-run it. Browser seat in emulator mode: `flutter build web --dart-define=FIREBASE_EMULATOR_HOST=localhost` (not done yet) |
| 4. Fix plan | Done | See "Fix plan" below |
| 5. Implement | In progress | Lane A done, Lane B done (agent; tests in `multiplayer_concurrency_fixes_test.dart`), Lane D partly done, Lane C waits for the race harness. Open item: server `leaveGame` forfeit; the client has a `TODO(server)` in multiplayer_service `leaveGame` to switch to `_gameAction(gameId,'leaveGame')` |
| 6. Critic review | Round 1 done | No blockers. K1 (late dispose suspends the new game) fixed with screen owner tokens. K2 (MATCH OVER tap skipped the result) fixed. K3: the interstitial now shows in `_checkTournamentStatus` when the match is over (exit also counts as a break). K4: exit navigates first and the leave runs in the background; dialog text now says forfeit. K6: fail fast on permanent sync errors. K7: banner uses the letterbox band on 667px; header banner in FittedBox. Not done: K5 (retry a failed auto joker-open; low). Lane C needs its own critic pass |
| 7. Retest until clean | Pending | Commands: `flutter test` (apps/mobile) · `npm test`, `npm run test:sim` (functions) |
| 8. Finalize | Pending | Commit only when the user asks |

## User requirements for this cycle

- Test every game: Maya and multiplayer; 2–6 players; all modes; both themes; all avatars; desktop and mobile.
- Use an agentic setup with a critic that reviews results and code changes.
- Make the turn status text ("Your turn" and similar) bigger and well placed. Beta users found it too small.
- Reserve space for ads without covering gameplay.
- Hunt race conditions and deadlocks in code and scenarios.
- Suggest features and new table themes.
- Check every level: engine, server, client state, UI.
- Replace the default avatar (currently Doraemon, a copyrighted character) with an original design.

## Findings log

| ID | Source | Severity | Area | Finding | Status |
|---|---|---|---|---|---|
| S1 | Server agent | High | Coins | The host can remove the only opponent during a COIN game and win the whole prize (engine/multiplayer.js:316, multiplayer.js:371) | Fixed (14 Dec): a COIN host removal that leaves ≤1 player cancels the match and refunds everyone; unit test added |
| S2 | Server agent | High | Coins | `endGameByHost` is allowed during DECLARING or ROUND_OVER, so a losing host cancels and everyone is refunded, wiping a valid winner's prize (engine:305) | Fixed (14 Dec): COIN matches can be cancelled only before the first move; free tables any time; unit test added |
| S3 | Server agent | High | Deadlock | Timer 0 means no turn deadline; an idle but connected player freezes the game forever (multiplayer.js:9, engine:45, :225) | Fixed (14 Dec): hidden 120 s server cap on "no limit" tables (UI still shows no limit); unit test plus simulator coverage |
| S4 | Server agent | Medium | Stuck | Players can't leave a running game: `leaveTable` returns success:false, the client ignores it, and the player stays ACTIVE so the others wait out the timers (multiplayer.js:197) | Fixed (14 Dec): new `leaveGame` forfeit; `leaveTable` forfeits while PLAYING. A leave before the first move of a COIN match cancels and refunds (found by the race test: a lobby leave racing the start). Dropped players keep their drop penalty. 3 unit tests |
| S5 | Server agent | Medium | Stuck | A WAITING lobby whose host vanished is stuck forever and entry fees stay locked (multiplayer.js:254, :399) | Fixed (14 Dec): lobby presence ping every 60 s (`updatePresence(tableId)`); scheduled sweep removes and refunds seats silent >5 min (old app versions never pinged, so they are never swept). New index (status, presenceCheckAt) |
| S6 | Server agent | Medium | Account | The deleteAccount active-game check has limit(50), no status filter, ignores WAITING tables, and isn't atomic (economy.js:309) | Fixed (14 Dec): status-filtered game check plus collection-group seat check; marks DELETING (blocks joins), re-checks, reverts on failure. New indexes |
| S7 | Server agent | Medium | Duplicate cards | The game doc and the private hand doc arrive as separate snapshots, so a discarded card shows both in the hand and on the pile. The client should render only when `hand.version == me.handVersion` | Fixed (Lane B) |
| S8 | Server agent | Low | Contention | Every client calls `tick` every second after a deadline, each a full transaction, competing with real moves. Pre-check with a plain read of `nextWakeAt` | Fixed (14 Dec): client tick does a plain read first and skips the transaction when nothing is due |
| S9 | Server agent | Low | Lease | Heartbeats are sent only while IN_PROGRESS, not during DECLARING or ROUND_OVER | Fixed (Lane B) |
| S10 | Server agent | Low | Scheduler | A game whose tick always throws stays at the head of the scheduler queue; back off `nextWakeAt` on failure (multiplayer.js:412) | Fixed (14 Dec): scheduler backs off a failing game by 5 min and counts `tickFailures` |
| C1 | App agent | High | Maya/MP | The Maya game starts at app launch (game_provider:182 constructor microtask), and the countdown, auto-play and AI keep running on Home and after a system-back exit. The shared `gameUIProvider` then shows phantom animations and the joker overlay on the multiplayer table, where the overlay swallows taps | Fixed (Lane A) |
| C2 | App agent | High | Maya | `startNextRound` has no round-over guard. Double "Next Deal" during the interstitial await, a drop timeout, or a double tap re-deals or wipes a deal in progress (game_provider:786, screen :4907, :4813) | Fixed (Lane A) |
| C3 | App agent | Medium | Ads | An interstitial that never closes or throws blocks Next Deal (ads_service:124) | Fixed (Lane A) |
| C4 | App agent | High | Maya | `startNewGame` keeps old `roundScores` and drops `aiLevel`. A relaunch inherits stale totals, so Points gets an instant "Match Over", Pool eliminates early, and the difficulty resets (game_provider:733) | Fixed (Lane A) |
| C5 | App agent | Medium | Maya | An exception in Maya's delayed callbacks or the timeout discard freezes the turn forever (game_provider:1658/1769) | Fixed (Lane A) |
| C6 | App agent | Low | Engine | The state machine mutates the previous state's lists (state_machine:43-68) | Open |
| C7 | App agent | Low | Maya | The timer pause happens a frame late (screen:182). Pause synchronously before showDialog | Fixed (Lane A) |
| C8 | App agent | High | MP | The auto closed-joker open in the stream listener sets `isSubmitting`, so the player's draw tap does nothing, and it retries on every snapshot (multiplayer_providers:430-446, :518, :572) | Fixed (Lane B) |
| C9 | App agent | High | MP | `declareHand` returns isValid:true while another request is in flight, so Declare silently does nothing (:745) | Fixed (Lane B) |
| C10 | App agent | Medium | MP | `_hasShownResultDialog` is shared by the wrong-show and game-over dialogs, so the final result dialog can be suppressed (mp_table_screen:472, :1229) | Fixed (Lane B) |
| C11 | App agent | Medium | MP | The action-queue timeout doesn't stop the request; the next action runs concurrently; ticks share the queue (multiplayer_action_queue:57) | Fixed (Lane B) |
| C12 | App agent | Medium | MP | Leaving the table doesn't drop the player or cancel the listener; others wait (mp_table_screen:3367) | Fixed (Lane B) |
| C13 | App agent | Medium | MP | Initial sync failure leaves the stream dead; `emit()` gates out snapshots when the player is removed or the hand version is stale (multiplayer_service:2297) | Fixed (Lane B) |
| C14 | App agent | Low | MP | Small issues: dropGame catch skips `_sameDeal`; `submitFinalHand` double tap; lobby `context.go` in build (:138); `watchGame` called inside a listener | Fixed (Lane B) |
| U-core | UI agent | High | Turn text | The Maya and multiplayer tables draw on a fixed 1024×491 canvas scaled by s=min(W/1024,H/491) (game_table_screen:665, multiplayer_table_screen:3593). At 844×390 s=0.79 and at 667×375 s=0.65, so the 9.5px "YOUR TURN" shows at 7.5px and 6.2px | In progress: TurnBanner (Maya done) |
| U1–U13 | UI agent | High | Turn text | Turn, timer, life and toast text is 8.5–11.5px in code and 5.5–9px on screen (game :865-990, mp :3829-3946, opponents_layer :666/:776). `TurnIndicator` is never used. Plan: a TurnBanner above the hand in real pixels (16/18/20px headline), green/amber/red states, a timer ring on the active seat, haptics at 10s and 5s | In progress: TurnBanner (Maya done, multiplayer next) |
| U14/U15 | UI agent | Medium | Ads | The Home banner touches the bottom nav (accidental-click risk). The banner collapses until it loads, so the layout jumps. Reserve the slot; keep ≥12dp gaps | Fixed: slot reserved with 8/12px clearance |
| U16 | UI agent | High | Tap targets | Group/Drop/Sort/AI/MENU buttons are 22–30px tall on phones (minimum 44) | Fixed (Maya): buttons 52 canvas px, labels 15px |
| U17 | UI agent | Medium | Safe area | Neither game screen uses SafeArea, so a landscape camera cutout covers the left buttons | Fixed (Maya): SafeArea |
| U19 | UI agent | Medium | Toast | The canvas toast sets only `left` and runs under Declare | Open |
| U20/U21 | UI agent | Low | Text/contrast | Many labels under 10px; low contrast on lobby "Waiting…" (white24), "EMPTY", the life checklist | Open |
| U22–U24 | UI agent | Low | Consistency | 3 different toast designs; inconsistent breakpoints (1024 counts as both tablet and desktop); theme picker Row breaks past 3 themes | Open |
| Ads plan | UI agent | — | Ads | Game tables: no banner. Home: banner with clearance. Lobby/waiting room: 320×50 well below LEAVE. Final results: 300×250. Rewarded ads (coin rescue, double daily, double win) granted via SSV only. Interstitials only at match end | Planned |

## Decisions

- Android app ID stays `com.maya.rummy.maya_ai_rummy_mobile`.
- Don't write to production Firebase during testing.

## Feature and theme ideas (from the UI agent)

Features, by impact ÷ effort:
1. TurnBanner, haptics and timer ring
2. Rewarded coin rescue, plus doubled daily and win rewards
3. Remove-ads purchase and a VIP pack
4. Daily missions or a season track
5. Unlockable themes and card backs
6. One-tap rematch
7. Quick emotes
8. Streak push notifications
9. Guided first game

Themes:
- Monsoon Backwaters
- Diwali Night (festival limited-time offer)
- Jaipur Palace
- Noir High-Contrast (accessibility)
- Stadium Night (IPL season)
- Sandalwood Day (light)

Each theme needs 12 backdrops through `RummyTableTheme.backdrop()`.

## Fix plan

The work is split into lanes that don't share files, so parallel work can't collide.

**Lane A (Maya app; files: game_provider.dart, game_table_screen.dart, ads_service.dart, home_screen.dart).** Order: C1 → C4 → C2 → C3 → C5 → C7.
- **C1:**
  - Remove the constructor auto-deal.
  - Add `suspend()`, which bumps `_dealGeneration`, cancels the timer and blocks restarts.
  - A screen lifecycle guard suspends on leave and deals when the table is opened in the WAITING phase.
  - Reset `gameUIProvider` when leaving.
- **C4:** a new game starts with empty `roundScores` and keeps `aiLevel`.
- **C2:**
  - `startNextRound` runs only when the round is over.
  - `dropCurrentHand` returns bool, and the screen re-checks the round only after a successful drop.
  - Pause the clock synchronously before the drop dialog (C7).
- **C3:** wrap the interstitial in try/catch with a timeout; always continue in `finally`.
- **C5:** try/catch around Maya's draw and discard with a safe fallback.

**Lane B (multiplayer app; files: multiplayer_providers.dart, multiplayer_service.dart, multiplayer_action_queue.dart, multiplayer screens and widgets).**
- C8: separate joker-open flag, tried once per round.
- C9: don't claim success while busy.
- C10: two result-dialog flags.
- C11: the queue waits for the real request; ticks are stale-guarded.
- C12: leave = drop or forfeit, then stop watching.
- C13: retry the initial sync; don't gate out snapshots when unseated.
- C14: the small fixes.
- S7: render only when the versions match.
- S9: heartbeat in every non-COMPLETED status.
- Use a multiplayer-scoped UI state, or ignore Maya UI events (C1 part 2).

**Lane C (server; files: functions/*).** Start after the race harness finishes so it can re-run against the fixes.
- S1: a host removal in a COIN game with ≤1 survivor cancels and refunds everyone.
- S2: `endGameByHost` only before the first move (`turnNumber == 0`) or on FREE tables.
- S3: a server turn cap of 120s when the timer is 0.
- S4: a `leaveGame` forfeit action.
- S5: lobby heartbeat plus a scheduled sweep of stale WAITING players.
- S6: a status-filtered, atomic deleteAccount check.
- S8: a cheap pre-read before the tick transaction.
- S10: back off `nextWakeAt` on failure.
- Add tests for each.

**Lane D (UI, after A and B).**
- TurnBanner in real screen pixels: 16/18/20px headline, green/amber/red states, haptics.
- Timer ring on the active seat.
- Tap targets ≥44px.
- SafeArea.
- Toast width limit.
- Home banner clearance and a reserved slot.
- Lobby and results ad slots.

**Gate after each lane:**
1. `flutter analyze` and `flutter test` (326+ tests).
2. `npm test`, `npm run test:sim` and the race harness.
3. Critic agent review of the diff.
4. Browser check.

## Regressions caught during the cycle

- The Lane B action queue waited forever for a request that never settled, which broke `multiplayer_action_queue_test`. Fixed: the wait is bounded to one extra timeout period.
- C1 removed the auto-deal, so 4 tests that relied on it failed. Fixed: they now call `startNewGame()`, and `_engine` is initialised eagerly.

## Resume here (session paused 10 Dec 2026: usage limit)

1. **Lane C (server fixes S1–S6, S8, S10, plus a `leaveGame` forfeit)** was running as a background agent in a git worktree (`.claude/worktrees/…`). Check whether it left a diff there.
   - If it did: review the diff and apply it to the main checkout.
   - If not: redo the work from the "Fix plan" above.
   - Client follow-ups:
     - Swap the `TODO(server)` in `multiplayer_service.dart` `leaveGame` to `_gameAction(gameId,'leaveGame')`.
     - Make the lobby call `updatePresence(tableId)` every ~60 s.
2. **Race harness agent** (`functions/test/race.sim.js`, `fake_firestore.js`): check whether the files exist, then run and triage them.
3. **Last full Flutter run** (before the K-fixes): 295 pass, 41 fail.
   - 40 of the failures are header-banner overflow at 1024×768 and 1366×768 (18–52px). The FittedBox fix was applied after that run started; re-verify.
   - 1 failure: the flow test "drops until the match ends" (one mode). Investigate it; it's probably the new `startNextRound` guard or the K3 interstitial change.
   - Commands:
     - Re-run everything with `cd apps/mobile && flutter test`.
     - For details on one test, run it with `--dart-define=QA_VERBOSE=true --plain-name "<name>"`.
4. **Full live emulator run:** `cd functions && node test/live_bots.emu.js 1`. Also add a check for S1, where a host removal makes the host the COIN winner.
5. **Browser checks of the turn banner:**
   - Multiplayer phone: use the preview routes `/multiplayer-4p-preview`, or emulator mode.
   - Maya at 1024 and 1366.
6. **Critic pass 2** over Lane C plus the K-fixes, then retest. Repeat until clean, then finalize and update `QA_TEST_REPORT.md`.
7. **Pending from the user:** pick a default avatar, 1–6. See `apps/mobile/assets/avatars/candidates/_preview_sheet.png`.
8. **Not started yet** (from the UI audit):
   - Lobby and results ad slots.
   - Rewarded ads (they need server-side verification).
   - Timer ring on the active seat.
   - The U20–U24 text, contrast and consistency fixes.
   - The theme picker `Row` → `Wrap` change.
   - New themes (proposed in the ideas section; need art).

Files changed this cycle (all uncommitted):
- `game_provider.dart`
- `game_table_screen.dart`
- `home_screen.dart`
- `turn_banner.dart` (new)
- `google_ad_banner.dart`
- `ads_service.dart`
- `table_theme_picker.dart`
- `secret_joker_reveal_overlay.dart`
- the multiplayer providers, service, action queue, table screen and lobby screen
- tests: `maya_rule_fixes_test.dart`, `multiplayer_concurrency_fixes_test.dart`, and edits to 3 older tests
- `functions/test/live_bots.emu.js`
- the avatar candidates

## Session 14 Dec 2026 (resumed)

- **Full Flutter suite:** 336/336 pass. The header overflow at 1024 and 1366 and the flow-test failure are gone after the K-fixes.
- **Live emulator run 1** (old server, 81 min, 44 matches): 43 completed.
  - All 263 "card count 54 != shoe 108" failures were a harness bug. Pool eliminations down to 2 players correctly deal 1 deck; the harness now fixes the shoe size per round.
  - The "idle" deadlock was also a harness bug: the idle bot slept without anyone ticking, which real clients do. Fixed.
- **Lane C server fixes** S1–S6, S8, S10 applied directly; the agent's worktree was empty.
  - `npm test`: 17/17.
  - `game_matrix.sim.js 5`: 400 matches, 0 failures. The simulator now covers 28 leavers and timer-0 timeouts. Its fake clients also heartbeat while an idle turn runs out, as real apps do.
  - `race.sim.js`: seeds 1–120, 0 failures. Fake Firestore gained `collectionGroup`. The harness now expects a deadline on every turn, tolerates a racing leave ending the game, and skips stats for deleted profiles.
- **Client:** `leaveGame` documented (it goes through `leaveTable`, which now forfeits). The lobby pings presence every 60 s.
- **Critic pass 2 (server diff):** no blockers. All fixed the same day:
  - **H1:** the S1 cancel let a losing host wipe a coin match late by removing opponents. Coin host removals are now allowed only in the first 10 s before any draw; a host who has left or been eliminated can't remove anyone.
  - **H2:** the S10 back-off was a blind write that could resurrect COMPLETED games or delay AFK timeouts. It's now transactional (skipped if `nextWakeAt` changed; COMPLETED clears it). A scheduled tick with nothing to do recomputes a stale `nextWakeAt`.
  - **M1:** a "free redeal" by leaving or cancelling after seeing your cards. "Untouched" now means round 1, turn 0, DRAW_PHASE, and within 10 s of the start.
  - **M2:** a reopened free lobby got swept at once. Presence stamps are cleared when a table returns to WAITING, and the lobby pings immediately.
  - **L1:** the client no longer drops before leaving on the first move.
  - **L2:** suspended or deleting accounts can still leave.
  - **L3:** DELETING is reverted transactionally on any failure, and only if still DELETING.
  - **L5:** the lobby sweep is capped at 25 tables per run.
  - Not changed:
    - L4: old clients never ping, so they are never swept (by design).
    - L6: the index override is harmless.
  - **Retest after the fixes:**
    - `npm test`: 18/18.
    - Engine sim: 240 matches, 0 failures.
    - Race sim: seeds 1–120, 0 failures.
    - Flutter multiplayer tests: 27/27.
- **Live run 2 (emulators, done):** 44/44 matches completed, **0 failures**, in 76.7 min:
  - 126 rounds, 9,604 actions, 854 rejected (expected: duplicate taps, retries, tick storms);
  - 83 drops, 36 wrong shows, 91 declares, 3 missed submits, 2 host removals, 8 idle timeouts;
  - the chaos cases (idle, coin host-remove, missing submit) were the last matches, so they ran on the final code.
- **Final Flutter suite:** 336/336 pass.
- **Server status:** done. Remaining open items are client UI work: U20–U24, the theme picker Wrap, ad slots in the lobby and results screens, and K5 (retry a failed auto joker-open).
- **Deploy note:** run `firebase deploy --only firestore:indexes` before deploying the functions, because the new queries need the new indexes.
