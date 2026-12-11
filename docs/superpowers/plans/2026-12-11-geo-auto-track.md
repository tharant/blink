# Geo Auto Track Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Blink automatically runs `GeoManager` location tracking exactly while ≥1 qualifying live remote session exists (ssh/mosh/tunnel first; telnet/rlogin/nc/udptunnel behind the master switch), stops when the last one ends, with a global master switch and per-host tri-state override.

**Architecture:** A refcounted automation state machine co-located inside the existing `GeoManager` singleton (no new files, no pbxproj changes). Explicit acquire/release calls with per-session tokens at verified lifecycle points in `ssh.swift` and `mosh.swift`; the four long-lived `ios_system` commands are gated in `MCPSession._runCommand:`; a scene-transition reconcile catches missed releases.

**Tech Stack:** Objective-C (`GeoManager`, `BKHosts`, `MCPSession`), Swift (UIKit/SwiftUI settings, Combine session layer), XCTest.

**Spec:** `docs/superpowers/specs/2026-12-11-geo-auto-track-design.md` (the spec travels with this plan; executors read both).

## Global Constraints

- **Zero `project.pbxproj` edits; zero new files.** All code lives in the files named below; test code is appended to an existing `BlinkTests` file.
- **No permission/Info.plist/entitlements changes.** Location stays When-in-Use; no new background modes.
- **No location exposure into sessions** — no env vars, no OSC, no remote-side changes, no mosh xcframework changes.
- **Master switch default OFF** (absence of the `NSUserDefaults` key reads as OFF via `userSettingsValueForKey:` — confirmed).
- **Non-host command list is exactly** `telnet`, `rlogin`, `nc`, `udptunnel` (lowercase match; `nslookup` excluded).
- **Per-host override is device-local in v1** — `geoTrack` is NOT added to CloudKit `CKRecord` mapping (spec E10).
- **Commit style: plain imperative subject, no `feat:`/`fix:` prefixes** (upstream convention); atomic commits; `git commit -v`; do not change global git config. Fork-only changes (`.github/workflows/build.yml`, anything under `docs/`) never mix with feature commits.
- **No local compile/test on this Linux host.** Per-task verification is exact code + review; the compile+unit-test gate is the fork CI (`gh run watch <run-id> -R tharant/blink --exit-status`, `BlinkTests` scheme on iPad simulator) at Task 5. Device-only validation (background location matrix) happens on the rented Mac against §9 of the spec.
- Edge semantics E1–E10 (spec §8) are binding as recorded there.

## Review Focus

The five failure modes most likely to bite a real user, each pinned by a test in the owning task:

1. **One ssh session releases twice** (`kill()` runs again after the libssh exception path) — the user's tracker must never dip below zero or stop another session's tracking. Pinned by `testReleaseWithoutAcquireIsClamped` (Task 1) + the `_geoAcquired` token in Task 2.
2. **A mosh suspend AND its return both try to release** — exactly-once via the token; misrelease shows up as tracking dying on a suspended-then-resumed session. Pinned by token discipline in Task 3 + manual matrix rows (device).
3. **Mosh cold-restore has no alias** — must fall back to the master default, never crash on nil. Pinned by `testPolicyNilAliasFollowsMaster` (Task 1) + Task 3 pinning `geoHostAlias = nil` on the resume path.
4. **Grace-suspend fires while ssh is still live** — reconcile must NOT stop tracking while another qualifying session is alive (count > 0). Pinned by `testReconcileDoesNotStopWhileCounted` (Task 1).
5. **Master switch turned OFF with a user-owned track active** — manual tracking must survive; only automation-owned tracking stops. Pinned by `testToggleOffSparesUserTrack` (Task 1).

---

### Task 1: GeoAutomation core in GeoManager (must complete first)

**Files:**
- Modify: `Blink/GeoManager.h` (public API block at end of header, ~`:40-54`)
- Modify: `Blink/GeoManager.m` (state machine + policy; methods near `start`/`stop` at `:145-171`, `:254-263`)
- Modify: `Blink/Commands/geo.m:104-192` (manual `track`/`stop` call user entry points)
- Modify: `Blink/SpaceController.swift:1097-1120` (`toggleGeoTrack` routes through user entry points)
- Test: append `GeoAutoTests` class to the end of existing `BlinkTests/SessionParamsTests.swift`

**Interfaces:**
- Consumes: existing `GeoManager` singleton (`[GeoManager shared]`, `-start`, `-stop`, `traking`), `BKHosts.withHost:`, `BKUserConfigurationManager` class API.
- Produces (used by Tasks 2, 3, 4, 5 — Swift sees these via `Blink/Blink-bridge.h:70` which already imports `GeoManager.h`; ObjC call sites import the header):

```objc
// GeoManager.h (new public block)
- (void)geoAutoAcquire;      // +1 qualifying session; start per rules below
- (void)geoAutoRelease;      // -1 (clamped); stop per rules below
- (void)geoUserStart;        // manual track (geo track / quick action / keybinding)
- (void)geoUserStop;         // manual stop (geo stop / quick action)
- (void)geoAutoFeatureToggledOff; // master switch turned off
- (void)geoAutoReconcile;    // suspend-funnel backstop
+ (BOOL)geoAutoPolicyForHostAlias:(NSString * _Nullable)alias; // nil → master only
+ (BOOL)geoAutoPolicyForLongLivedCommand;                      // master only
// TEST HOOK (marked in header comment):
- (void)_geoAutoTestSetSessionCount:(NSInteger)count;
```

**State and rules** (new ivars; `@synchronized(self)` in every public method above; existing ivars untouched):
- `NSInteger _autoSessionCount`, `BOOL _autoTrackingActive`, `BOOL _userTrackRequested`, `BOOL _userLockActive`.
- `geoUserStart`: if `!_traking` → `[self start]`; set `_userTrackRequested = YES`. (`geoUserStop`: `[self stop]`; clear `_userTrackRequested` and `_autoTrackingActive`.)
- `lockInDistance:` success sets `_userLockActive = YES`; `[self stop]` clears both `_userLockActive` and `_autoTrackingActive` (existing lock-trip path already routes through `stop`, spec E4).
- `geoAutoAcquire`: `_autoSessionCount++`; if `master off` → return. If `_traking` already → return. If `!_userLockActive` → `[self start]`, `_autoTrackingActive = YES`.
- `geoAutoRelease`: `_autoSessionCount = MAX(0, -1)`; if `== 0 && _autoTrackingActive && !_userTrackRequested && !_userLockActive` → `[self stop]`, `_autoTrackingActive = NO`.
- `geoAutoFeatureToggledOff`: if `_autoTrackingActive && !_userTrackRequested` → `[self stop]`; `_autoTrackingActive = NO`. Count is NOT reset (stale-session release correctness, spec §1 rule discussion).
- `geoAutoReconcile`: identical condition as release at zero, minus the count change.
- `geoAutoPolicyForHostAlias:` → `NO` if `!BKUserConfigurationManager userSettingsValueForKey:BKUserConfigAutoGeoTrack`; `alias == nil` → master result; `BKHosts *h = [BKHosts withHost:alias]`; `h == nil` → master result; `h.geoTrack == BKGeoTrackOff` → `NO`; else `YES` (Inherit/On).
- `geoAutoPolicyForLongLivedCommand` → master switch result only.

- [ ] **Step 1: Write the tests first** — append to `BlinkTests/SessionParamsTests.swift` a `final class GeoAutoTests: XCTestCase` (XCTest, calls the ObjC API directly). Exact test list with assertions:
  - `testPolicyMasterOffAlwaysNo` — master OFF (`[BKUserConfigurationManager setUserSettingsValue:NO forKey:BKUserConfigAutoGeoTrack]`): `geoAutoPolicyForHostAlias(nil) == false`, `geoAutoPolicyForHostAlias("x") == false`, `geoAutoPolicyForLongLivedCommand == false`.
  - `testPolicyNilAliasFollowsMaster` — master ON: `geoAutoPolicyForHostAlias(nil) == true`; `geoAutoPolicyForLongLivedCommand == true`.
  - `testAcquireStartsReleaseStops` — master ON: `acquire → traking == true`; `release → traking == false`.
  - `testReleaseWithoutAcquireIsClamped` — `acquire; release; release; acquire → traking == true` (proves the clamp did not poison the counter).
  - `testUserTrackSurvivesSessionRelease` — `geoUserStart; acquire; release → traking stays true`; then `geoUserStop → traking == false`.
  - `testAcquireWhileUserOwned` — `geoUserStart; acquire; release → traking still true`.
  - `testToggleOffStopsOnlyAutoTrack` — `acquire; featureToggledOff → false`; `geoUserStart; featureToggledOff → traking stays true`.
  - `testUserStopSuppressesRearmUntilBoundary` (E5) — `acquire; acquire; geoUserStop → traking == false`; `release; release; acquire → traking == true`.
  - `testReconcileDoesNotStopWhileCounted` — `acquire; acquire; reconcile → traking stays true`; `_geoAutoTestSetSessionCount:0; reconcile → traking == false`.
  - Per-host mode matrix (pure resolver, no store dependency): test `geoAutoPolicyForHostAlias` behavior indirectly via `BKHosts.withHost:` on an unknown alias asserting master-default (`true`), plus one saved-temporary-host assertion if `BKHosts.withHost:` on a non-existent alias provably returns `nil` (check `- (instancetype)withHost:` in `BlinkConfig/BKHosts.m` first; if it creates records instead, drop the saved-host test and rely on the nil-alias tests — note the choice in the body).
  - Every test's `tearDown`: master OFF restore (`setUserSettingsValue:NO`), `[GeoManager.shared geoUserStop]`, `[GeoManager.shared geoAutoFeatureToggledOff]` (singletons — state must not leak between tests).
- [ ] **Step 2: (Not runnable locally)** — note skipped compile/test with reason "no Xcode on Linux; CI gate at Task 5" in the PR/commit thread.
- [ ] **Step 3: Implement the header API + state machine in `GeoManager.h/.m`** per the rules above; wire `geo.m:127` (`track` → `geoUserStart`; `stop` at `:162` → `geoUserStop`) and `SpaceController.toggleGeoTrack` (`:1097-1120`: start branch → `geoUserStart`, stop branch → `geoUserStop`). Do not rename or alter existing `-start`/`-stop`/`-lockInDistance:` behavior.
- [ ] **Step 4: Commit**
```bash
git add Blink/GeoManager.h Blink/GeoManager.m Blink/Commands/geo.m Blink/SpaceController.swift BlinkTests/SessionParamsTests.swift
git commit -v -m "GeoAutomation state machine in GeoManager with policy and user entry points"
```

### Task 2: SSH hooks

**Files:**
- Modify: `Blink/Commands/ssh/ssh.swift` only.

**Interfaces:**
- Consumes (Task 1): `GeoManager.shared().geoAutoAcquire()`, `.geoAutoRelease()`, `GeoManager.geoAutoPolicyForHostAlias(_:)`.
- Produces: nothing consumed downstream.

- [ ] **Step 1: Add `private var _geoAcquired = false` to `BlinkSSH`.**
- [ ] **Step 2: Acquire once per connection** inside `start()` at the success branch right where `"Connected to \(addr)"` is printed (`ssh.swift:209-212`) — this single site covers the interactive-shell, exec, and blocking-tunnel (`cmd.blocks`) uses because they all share the established, still-open connection:
```swift
if GeoManager.geoAutoPolicy(forHostAlias: cmd.hostAlias) {
    self._geoAcquired = true
    GeoManager.shared().geoAutoAcquire()
}
```
  (Match the exact Swift-imported spelling of the Task 1 ObjC selectors; `cmd.hostAlias` is `SSHCommand.hostAlias`.)
- [ ] **Step 3: Release exactly once in `kill()`** (`ssh.swift:524-546`) — first statement:
```swift
if _geoAcquired {
    _geoAcquired = false
    GeoManager.shared().geoAutoRelease()
}
```
  All disconnect paths (normal completion `:338-342`, `.failure` `:242-251`, session exception `:204-207`) funnel here — verify by reading those three sites before committing.
- [ ] **Step 4: Static self-check** — confirm `_geoAcquired` has exactly one write-to-false site and no second acquire path.
- [ ] **Step 5: Commit**
```bash
git add Blink/Commands/ssh/ssh.swift
git commit -v -m "Acquire and release geo auto tracking around live ssh connections"
```

### Task 3: Mosh hooks

**Files:**
- Modify: `Blink/Commands/mosh/mosh.swift` only.

**Interfaces:**
- Consumes (Task 1): same three API members as Task 2.
- Produces: nothing consumed downstream.

- [ ] **Step 1: Add `var geoHostAlias: String? = nil` and the acquire token `private var _geoAcquired = false` to `BlinkMosh`.** On the fresh-connect path in `main()` where the `MoshCommand` is parsed (the else-branch at `mosh.swift:123-141` creating the instance for `startMoshServer`), set `geoHostAlias` from the parsed alias. The resume re-entry path (`mosh.swift:119-122` creating `BlinkMosh` from encoded `MoshParams`) must leave it `nil` (spec E2). Pin: exactly two creation sites in `main()`; only the fresh one carries the alias.
- [ ] **Step 2: Acquire at `moshMain(_:)` entry** (`mosh.swift:246`, BEFORE the `mosh_main(...)` call at `:267`) — both fresh and resume paths pass here:
```swift
if GeoManager.geoAutoPolicy(forHostAlias: self.geoHostAlias) {
    self._geoAcquired = true
    GeoManager.shared().geoAutoAcquire()
}
```
- [ ] **Step 3: Release with the token at BOTH termination forms** (exactly-once is guaranteed because the token clears):
  - **M3 (suspend/encode)**: in `suspend()` (state-capture path, `mosh.swift:500s-540s`) — after the state capture completes, `if _geoAcquired { _geoAcquired = false; GeoManager.shared().geoAutoRelease() }` (spec: state encode happens before return, builder check).
  - **M2 (final return)**: at the single return of `moshMain` after `mosh_main` returns (`:267-283`) — `if _geoAcquired { _geoAcquired = false; geoAutoRelease() }` (covers final disconnect with no encoded state; if suspend already released, `hasEncodedState == true` and the token is already gone).
- [ ] **Step 4: Static self-check** — alias set on exactly one creation site; token cleared in exactly two guarded sites.
- [ ] **Step 5: Commit**
```bash
git add Blink/Commands/mosh/mosh.swift
git commit -v -m "Acquire and release geo auto tracking around mosh sessions honoring suspend state"
```

### Task 4: Settings — master switch + per-host override

**Files:**
- Modify: `Settings/ViewControllers/UserConfiguration/BKUserConfigurationManager.h` (+ extern) `.m` (+ definition)
- Modify: `Settings/SettingsView.swift` (`Section("Configuration")`, `:154-191`)
- Modify: `BlinkConfig/BKHosts.h` (enum + property + selector extension), `BlinkConfig/BKHosts.m` (coder, save plumbing)
- Modify: `Settings/ViewControllers/BKHosts/HostView.swift` (picker + `_saveHost()` `:708-741`)

**Interfaces:**
- Consumes (Task 1): `GeoManager.shared().geoAutoFeatureToggledOff()` (toggle-off wiring), `BKUserConfigurationManager` class API (existing).
- Produces: `BKGeoTrackMode` enum and `BKHosts.geoTrack` (`NSInteger`) — read by Task 1's policy at runtime; `BKUserConfigAutoGeoTrack` key string.

- [ ] **Step 1: Master switch key** — add to `.h:35-40` block: `extern NSString *const BKUserConfigAutoGeoTrack;`; define in `.m` beside its siblings: `NSString *const BKUserConfigAutoGeoTrack = @"autoGeoTrack";`.
- [ ] **Step 2: Inline Toggle in `SettingsView.swift` `Section("Configuration")`** (do NOT use the storyboard Auto Lock row pattern — it is `RowWithStoryBoardId`, `:175-181`): `@State private var autoGeoTrack` initialized from `BKUserConfigurationManager.userSettingsValueForKey(BKUserConfigAutoGeoTrack)`; `Toggle("Auto Geo Track", isOn: $autoGeoTrack)` with a one-line caption "Keep location tracking active while remote sessions are live"; `.onChange` → `setUserSettingsValue(_:forKey:)` and, when turning OFF, `GeoManager.shared().geoAutoFeatureToggledOff()`. Follow the surrounding rows' layout idiom (label + optional caption under it).
- [ ] **Step 3: per-host field** —
  - `BKHosts.h` next to `BKMoshPrediction` (`:36-41`): `typedef NS_ENUM(NSInteger, BKGeoTrackMode) { BKGeoTrackInherit = 0, BKGeoTrackOn = 1, BKGeoTrackOff = 2 };`
  - `BKHosts.h` property beside `prediction` (`:71`): `@property (nonatomic) NSInteger geoTrack;`
  - Extend BOTH selectors — `+ (instancetype)saveHost:...` (`:88-107`, append `geoTrack:(NSInteger)geoTrack` last) and `- (id)initWithAlias:...` (`:119-130+`, same position) — and update **every** call site found by `grep -rn "saveHost:" BlinkConfig Settings Blink && grep -rn "initWithAlias:" BlinkConfig Settings Blink` (expected: `HostView.swift:_saveHost`, `BKHosts.m` internal `withiCloudId:`/copy paths — pass `BKGeoTrackInherit` there; `hostFromRecord:` passes `BKGeoTrackInherit`, NO CKRecord mapping for the field per E10).
  - Coder: decode `NSInteger` with `@"geoTrack"` in `initWithCoder` (`:50-83`), encode in `encodeWithCoder` (`:85-109`).
- [ ] **Step 4: HostView picker** — three-way row "Auto Geo Track" (Global default / On / Off) in the SSH section (`:536-550` area), modeled on `AgentForwardPromptPickerView.swift` idiom: `@State private var _geoTrack: Int`, initialized from `host.geoTrack` in `init`, saved through `_saveHost()`'s `saveHost(...)` call (`:708-741`, new trailing parameter). Applies to both ssh and mosh of that alias.
- [ ] **Step 5: Commit**
```bash
git add Settings/ViewControllers/UserConfiguration/BKUserConfigurationManager.h Settings/ViewControllers/UserConfiguration/BKUserConfigurationManager.m Settings/SettingsView.swift BlinkConfig/BKHosts.h BlinkConfig/BKHosts.m Settings/ViewControllers/BKHosts/HostView.swift
git commit -v -m "Add auto geo track master switch and per-host override setting"
```

### Task 5: Integration, reconcile sites, CI gate (sequential — after Tasks 1-4)

**Files:**
- Modify: `Sessions/MCPSession.m` (`_runCommand:` bracket, ~`:155-246`)
- Modify: `Blink/SceneDelegate.swift` (`sceneWillEnterForeground` `:156-163`; `suspendActiveMachines` `:233-257`)
- Create: `docs/superpowers/specs/geo-auto-track-mac-notes.md` (device checklist skeleton — docs commit, never in a feature commit)
- Verify: fork CI green

**Interfaces:**
- Consumes: Task 1's full API.

- [ ] **Step 1: C1/C2 in `MCPSession._runCommand:`** — extract the command word once (first whitespace token of the cmdline, lowercased); if `∈ {telnet, rlogin, nc, udptunnel}` AND `+geoAutoPolicyForLongLivedCommand` → `BOOL _geoCmdAcquired = YES; [GeoManager.shared geoAutoAcquire];` BEFORE `ios_fork()`/`ios_system(cmdline)`; after `ios_waitpid(_pid)` returns: `if (_geoCmdAcquired) { [GeoManager.shared geoAutoRelease]; }`. The list is a static `NSArray<NSString *>` constant near the method.
- [ ] **Step 2: R1 reconcile sites in `SceneDelegate.swift`** — call `[GeoManager.shared geoAutoReconcile]` at: end of `sceneWillEnterForeground`, and end of `suspendActiveMachines` (its callers — background grace timer and device lock — all funnel here; spec R1). No `AppDelegate.m` changes.
- [ ] **Step 3: Cross-task consistency scan** — grep the branch for `_geoAcquired`, `geoAutoAcquire`, `geoAutoRelease`, `geoTrack`, `geoHostAlias` and re-read each hit against the spec tables (S1-S3, M1-M3, C1-C2). Fix mismatches in the owning file.
- [ ] **Step 4: Push and gate**
```bash
git push fork feat/geo-auto-track
gh run list -R tharant/blink -b feat/geo-auto-track --json databaseId,status -L 1
gh run watch <databaseId> -R tharant/blink --exit-status
```
Expected: `BlinkTests` job PASS, including `GeoAutoTests`. Any compile error: fix in the owning file, `git commit -v`, re-push, re-watch (repeat — zero-pbxproj rule means fixes are small).
- [ ] **Step 5: Unit-test failures on CI** — if a `GeoAutoTests` assertion fails, fix the CODE (state machine) unless the test itself misreads the E-semantics; re-run gate.
- [ ] **Step 6: docs commit** — create `geo-auto-track-mac-notes.md` with the §9 manual matrix as checkboxes + the Mac runbook reference; commit as a separate docs commit (`git commit -v -m "Add device verification notes for geo auto track"`).
