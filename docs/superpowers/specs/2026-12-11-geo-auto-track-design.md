# Design: Geo Auto Track (keep-alive automation)

- **Date:** 2026-12-11
- **Branch:** `feat/geo-auto-track` (off `raw`, the repo's default branch)
- **Status:** builder-checked; corrections applied — awaiting Jacob's
  answers (§Open items) + approval
- **Author:** Garion (agent) with Jacob (owner)

## Intent and why

Blink Shell keeps itself alive in the background via location tracking:
`GeoManager` sets `allowsBackgroundLocationUpdates = YES` under the
`location` background mode (`Blink/GeoManager.m:145-157`,
`Blink/Info.plist:169-173`). Turning `geo track` on manually is the
practical way to prevent iOS from suspending Blink while a remote
session is live — and forgetting `geo stop` afterwards drains the
battery for nothing.

**The problem:** remembering `geo track` / `geo stop` around every
remote connection is manual overhead and has been forgotten at both
ends ("bitten before" — Jacob).

**The feature:** while the *auto geo track* setting is enabled, Blink
starts location tracking exactly when it becomes necessary — i.e. while
there is at least one live remote connection — and stops it again when
the last one goes away. Per-host overrides allow keeping or suppressing
the behavior for specific hosts.

The remote side neither receives nor needs location data. There is no
exposure mechanism in this design (no env vars, no OSC, no binary
changes). `ssh`/`mosh` logic is in-tree Swift/ObjC; `telnet`/`nc` live
in the prebuilt `network_ios.framework` which is referenced, not
rebuilt.

## Facts the design is built on (recon, verified)

All paths relative to repo root; line numbers from `feat/geo-auto-track`
 (= `raw` at f0e-ish HEAD of 2026-12-11).

### geo / GeoManager today

- `geo` command: `Blink/Commands/geo.m:105` (`geo_main`), dispatch at
  :116; `track|lock|stop|current|last|authorize`; registered in
  `Resources/blinkCommandsDictionary.plist:126-131`.
- `GeoManager` (`Blink/GeoManager.m`, header `Blink/GeoManager.h:40-54`)
  is an **app-global singleton** (`dispatch_once`, m:132-139). It is
  **not per-session**; ivars `CLLocationManager *_locManager`,
  `_recentLocations` (ring buffer, max 200), `_lockDistanceInMeters`,
  `_lockCenter`.
- **Single-track only**: `start` guards `if (_traking) return;` (m:146-148).
  `stop` (m:254-263) is a benign no-op if not tracking. Posts
  `BLGeoTrackStateChangeNotification` (observed only by
  `Blink/SpaceController.swift:297,1124-1126` for layout and
  `Blink/BlinkMenu.m:329-336` for the menu state indicator).
- `start` sets `desiredAccuracy = 100000` (low precision),
  `allowsBackgroundLocationUpdates = YES`,
  `pausesLocationUpdatesAutomatically = NO`, then
  `startUpdatingLocation`. Background survival is *not* solely the
  location mode: the app also runs a background-extension task whose
  grace timer (`Blink/AppDelegate.m:53,178-202`) calls
  `SceneDelegate.suspendActiveMachines()` ≈≤5 min after all scenes
  background (device lock: immediately, AppDelegate.m:161-176),
  suspending machines regardless of tracking state. Net effect of
  tracking on: the *process* stays alive — ssh/tunnel sessions stay
  fully live indefinitely; mosh children park per Blink's existing
  suspend design and resume instantly from encoded state (E9).
- `lockInDistance:` (m:159-171) is the high-accuracy geofence variant;
  its exit-trip posts `BLGeoLockNotification` (m:184-187) whose banner
  says sessions are terminated — but **no observer exists in the repo**
  (verified by grep); the banner text is aspirational today.
- Manual start paths: `geo track` (geo.m:127) and
  `SpaceController.toggleGeoTrack` (SpaceController.swift:1097-1120,
  quick-action menu + `toggleGeoTrack` keybinding,
  `KB/Native/Model/KeyBindingAction.swift:70`, dispatched at
  SpaceController.swift:767).
- Permissions: only `NSLocationWhenInUseUsageDescription`
  (`Blink/Info.plist:123-124`); entitlement
  `com.apple.security.personal-information.location = true`
  (`Blink/Blink.entitlements`). **Design adds no permission changes.**
- Location **does not reach sessions today**: no `GEO` env var exists;
  consumption is `geo current` / `geo last N` stdout only (geo.m:166-169).

### Session lifecycle hook points (ssh)

- `BlinkSSH` (`Blink/Commands/ssh/ssh.swift:50-88`) is an `ios_system`
  command, not a `Session` subclass. Its `start()` (`ssh.swift:112-123`)
  chains a Combine publisher.
- **Connect (shell)**: auth success prints `"Connected to \(addr)"`
  (ssh.swift:209-212) and the shell goes live after
  `conn.requestInteractiveShell(...)` →
  `SSHPool.register(shellOn: conn)` (ssh.swift:333-359; register at :357).
- **Connect (blocking tunnel)**: `cmd.blocks` tunnels keep the
  `SSHClientControl` alive in `SSHPool`
  (`Blink/Commands/ssh/SSHPool.swift`, gated in
  `Blink/Commands/ssh/SSHCommand.swift`); a tunnel *is* a live
  connection per agreed semantics.
- **Disconnect**: all paths funnel into `kill()` (ssh.swift:524-546):
  normal completion via `handleCompletion → self?.kill()`
  (ssh.swift:338-342; `SSH/Streams.swift:60-157`), connection failure
  (`.sink` `.failure`, ssh.swift:242-251), and mid-session transport
  errors via `handleSessionException → self.kill()`
  (ssh.swift:204-207, `SSH/SSHClient.swift:267-275`).
  **Every ssh disconnect is final** (ssh has no roaming resume), so no
  transient/final distinction is needed for ssh.

### Session lifecycle hook points (mosh)

- `BlinkMosh: Session` (`Blink/Commands/mosh/mosh.swift:70,97-111`),
  run by `MCPSession._runMoshWithArgs` (`Sessions/MCPSession.m:188-189,
  262-276`) as an attached child session.
- **Stage 1 (ssh bootstrap)** ends when `MoshServerParams` parse yields
  `MOSH CONNECT …` (mosh.swift:232-235; bootstrap :304-376).
- **Stage 2 (UDP)**: `mosh_main(...)` (mosh.swift:246-283) blocks in the
  prebuilt C++ client (`mosh.xcframework`, pinned by
  `xcfs/Package.swift`; command code is in-tree, C++ is not touched).
- **Suspend/resume is NOT a disconnect.** Suspend captures resumable
  state (`stateCallback → putEncodedState`, mosh.swift:87-95, 542-548;
  escape suspend :513-528); app-scene suspensions funnel through
  `Machine.suspend()` → `MCPSession.suspend`
  (`Sessions/MCPSession.m:319-323`, which suspends only a live mosh
  child). Resume re-enters: `MCPSession.executeWithArgs` sees
  `childSessionType == @"mosh" && hasEncodedState` and creates a *new*
  `BlinkMosh` that re-enters `mosh_main` with the encoded state
  (MCPSession.m:95-105; mosh.swift:119-122, 259-260).
- **Final disconnect** = `mosh_main` returns with **no** encoded state
  (`MCPSession.m:188-192` mirrors `sessionParams.hasEncodedState`).
- **Cold restore loses host identity**: a restored mosh session carries
  only ip/port/key (`MoshParams`, `Sessions/SessionParams.swift:62-123`)
  — no `hostAlias`. Per-host policy therefore cannot be re-derived on
  restore; the design accepts the global default there (edge case E2).

### Long-lived `ios_system`-driven commands

- Dispatch: `Frameworks/ios_system/ios_system.m:2187` (`ios_system`),
  command tables are plists; Blink registers
  `Resources/blinkCommandsDictionary.plist` via
  `Blink/Terminal/TerminalEnvironment.swift:134-140`; extra
  sideLoading commands are disabled (TerminalEnvironment.swift:124).
- `MCPSession._runCommand:` (`Sessions/MCPSession.m:~155-246`) per
  command: duplicates `_cmdStream`, `ios_setStreams`, `ios_fork()`,
  `ios_system(cmdline)`, then `ios_waitpid(_pid)` — the command's
  lifetime is bracketed in this one function, which is the natural
  acquire/release site.
- **Long-lived candidates** (evidence):
  - `telnet` and alias `rlogin` → `telnet_main`
    (`Resources/commandDictionary.plist:362-367, 285-291`),
    session-like, holds TCP until user quits; source external.
  - `nc` (`netcat`) → `netcat_main` (plist:222-228), long-lived capable
    (listen/relay modes); source external.
  - `udptunnel` → `udptunnel_main` (`Blink/Commands/udptunnel/udptunnel.m:583`),
    long-lived select() relay, **source in tree**.
  - `nslookup` (plist:229-235) has an interactive REPL but is
    **excluded** by decision (borderline, DNS-utility not a session).
- `curl`/`scp`/`sftp`/`ping`/etc. are short-lived → excluded.
- `mosh` is **not** in any plist — `MCPSession` intercepts it
  (MCPSession.m:188-189).

### Settings architecture

- Global simple booleans: `BKUserConfigurationManager`
  (`Settings/ViewControllers/UserConfiguration/BKUserConfigurationManager.m:47`,
  keys `.h:35-40`) — NSUserDefaults dict `userSettings`; this is the
  established home for simple yes/no toggles (`iCloudSync`, `autoLock`).
  Rich global prefs live in `BLKDefaults` (archived `~/.blink/defaults`).
- Per-host: `BKHosts` (`BlinkConfig/BKHosts.h:56-81`) archived to
  `~/.blink/hosts`; per-string keyed coder (`BKHosts.m:50-83,
  85-109`); enum precedent `BKMoshPrediction` (BKHosts.h:36-41) and
  `BKAgentForward` (:49-53); **mirrored to iCloud `CKRecord`s**
  (BKHosts.m:421-452 / 454-486) — any new per-host field MUST be added
  there or it silently drops on sync.
- Per-host editor UI: `Settings/ViewControllers/BKHosts/HostView.swift`
  (`struct HostView` :437; save `_saveHost()` :708-741 →
  `BKHosts.saveHost(...)`); picker precedent:
  `MoshCustomOptionsPickerView.swift:93-124`,
  `AgentForwardPromptPickerView.swift`.
- Settings root: `Settings/SettingsView.swift` — `Section("Configuration")`
  :154-191 (Auto Lock is there as a simple toggle precedent).
- Merge/override chain existing: CLI > per-host > global > built-in
  (`BlinkConfig/BKConfig.swift:73-81`,
  `Blink/Commands/mosh/MoshClientParams.swift:44-54`).

### Build-system constraint (shapes the implementation)

- No XcodeGen/Tuist (`project.yml` / `Project.swift` absent); the
  Xcode project is a hand-managed `Blink.xcodeproj/project.pbxproj`.
- **Decision [builder/Garion]: make ZERO project.pbxproj edits.** All
  new code is co-located into files that are already compile targets:
  - `GeoAutomation` logic lives inside `Blink/GeoManager.{h,m}`
    (ObjC, already in target; both Swift and ObjC call sites can call it).
  - Policy enum lives in `BlinkConfig/BKHosts.h` next to
    `BKMoshPrediction`/`BKAgentForward`.
  - Settings UI touches only existing Swift files.
- Consequence: no new files, no new targets, no new frameworks. The
  largest compile risk is therefore ordinary Swift/ObjC drift, which is
  cheap to fix on the rented Mac.

## Goals

- G1. Tracking starts automatically when the first qualifying live
  remote connection comes up and stops when the last one ends
  (refcounted, host-agnostic: one tracker, many sessions).
- G2. Feature master switch; ssh/mosh sessions default **on** while the
  master switch is enabled; other long-lived commands default **off**.
- G3. Per-host override tri-state (inherit global / force on / force
  off) for ssh and mosh of that host alias.
- G4. Manual `geo track` / quick-action / keybinding behavior unchanged;
  automation never cancels user-initiated tracking.
- G5. Mosh suspend/resume and app-scene suspend never count as
  disconnect; cold-restored mosh falls back to the global default.
- G6. Zero `project.pbxproj` changes; all code co-located in existing files.

## Non-goals

- N1. No exposure of location into sessions (no env var, no OSC, no
  remote-side changes).
- N2. No relocation of `GeoManager` internals; no accuracy or permission
  changes; no `NSLocationAlwaysAndWhenInUseUsageDescription` addition.
- N3. No `geo lock` automation (lock trips terminate-session behavior —
  keep it manual; design only *defers* to it, see E4).
- N4. No per-host policy for non-host commands (telnet/nc/udptunnel
  have no `BKHosts` entity; they follow the global switch only).
- N5. No persisting host alias into mosh restore metadata (v1; noted in
  "later work").
- N6. No new notifications/banners for auto start/stop (the Geo
  quick-action menu item reflects tracking by reading
  `GeoManager.shared.traking` at menu-build —
  BlinkMenu.m:329-336 — free in practice; the matrix includes a
  rebuild check).

## Anti-goals (failure conditions)

- A1. Tracking running while no qualifying session is live (battery
  regression vs. today's *intended* manual use).
- A2. Manual `geo track` being stopped by automation.
- A3. A suspend/resume cycle (mosh or scene) leaking or dropping the
  count (double-release or missed-release).
- A4. Location permission prompt appearing when the master switch is
  off. (When on and permission unset, behavior matches manual
  `geo track` today — the system prompt appears; that is accepted.)

## Approaches considered

### A. Managed counter at session boundaries (CHOSEN — Jacob)

A small `GeoAutomation` state machine, co-located in `GeoManager`,
fed by explicit acquire/release calls at the verified hook points.
Count zero → `GeoManager.stop` (guarded by ownership rules). A
reconcile pass on scene transitions catches missed events.

- Pros: precise, ownership-explicit, testable as pure logic, no new
  plumbing in Blink's registries.
- Cons: acquire/release discipline required at ~8 call sites; mitigated
  by per-session acquire-tokens (exactly-once release) + reconcile.

### B. Derived liveness from existing registries (rejected)

Same hooks, but after each event Blink re-derives "any live remote
session?" from SSHPool / mosh children / running commands and toggles.

- Rejected because those registries do not expose "long-lived command
  running" (verified: only `activePager`-style special cases exist,
  ios_system.m:446-448) — the plumbing would be built anyway, spread
  across more subsystems, with the same result.

## Detailed design

### 1. Ownership + counter (in `GeoManager.h/.m`)

New ObjC API on `GeoManager` (co-located, no new files):

```objc
// GeoManager.h
typedef NS_ENUM(NSInteger, BKGeoAutoState) { ... };      // not needed publicly
- (void)geoAutoAcquire;                                   // +1 qualifying live session
- (void)geoAutoRelease;                                   // -1; stop when 0 per rules
+ (BOOL)geoAutoPolicyForHostAlias:(NSString *)alias;      // nil → master switch only
+ (BOOL)geoAutoPolicyForLongLivedCommand;                 // master switch only
- (void)geoAutoFeatureToggledOff;                         // called when master switch turns off
- (void)geoAutoReconcile;                                 // scene-transition safety net
```

State (new ivars, protected by `@synchronized(self)` — the existing
class has no lock; all mutations are main-queue events except mosh
thread exits, so a lock is the honest minimum):

- `NSInteger _autoSessionCount` — refcount of qualifying live sessions.
- `BOOL _autoTrackingActive` — automation started the current tracking.
- `BOOL _userTrackRequested` — manual path (`geo track`, quick action,
  keybinding) set tracking since last stop.
- `BOOL _userLockActive` — `lockInDistance:` ran and not yet tripped/stopped.

Rules:

1. `geoAutoAcquire`: if master switch off → no-op. `_autoSessionCount++`.
   If `_traking` already on → nothing more. Else if policy wants
   tracking and no `_userLockActive` →
   `[self start]` and `_autoTrackingActive = YES`.
2. `geoAutoRelease`: `_autoSessionCount = MAX(0, -1)`. If it reached 0
   **and** `_autoTrackingActive` **and** `!_userTrackRequested` **and**
   `!_userLockActive` → `[self stop]`, `_autoTrackingActive = NO`.
3. Manual start (`geo track` / `toggleGeoTrack`): sets
   `_userTrackRequested = YES` (inside the existing code path,
   `geo.m:127` and `SpaceController.toggleGeoTrack`) after `[self start]`.
4. Manual stop (`geo stop` / quick action): sets `_userTrackRequested = NO`
   and `_autoTrackingActive = NO`, then stops (automation defers: the
   *next* qualifying acquire event re-arms it; E5).
5. `lockInDistance:` successful start sets `_userLockActive = YES`; stop
   (manual or lock trip, m:184-187) clears it. E4 governs interaction.
6. `geoAutoAcquire`/`Release` are idempotent-safe under imbalance
   (clamp at 0 + reconcile) but call sites pair them via acquire tokens
   (below) so imbalance should not occur.
7. `BLGeoTrackStateChangeNotification` continues to be posted by
   `start`/`stop` unchanged. Its sole observer is
   `Blink/SpaceController.swift:297,1124-1126` (layout);
   `BlinkMenu.m:329-336` instead reads `GeoManager.shared.traking` at
   menu-build time for the Geo quick-action state.

### 2. Policy

```
qualifying(session) =
  master switch enabled                                  // BKUserConfigurationManager
  AND host rule:                                         // ssh/mosh only
       alias resolved: BKHosts.geoTrack == OFF  → false
                       == ON                    → true
                       == INHERIT (or no host)  → true   // ssh/mosh opt-in default
  restored mosh (no alias): INHERIT path                  // global default (E2)
non-host long-lived command (telnet/rlogin/nc/udptunnel) → master switch only
```

Master switch storage: `BKUserConfigurationManager` key
`BKUserConfigAutoGeoTrack = @"autoGeoTrack"` ( UserDefaults
`userSettings` dict, pattern of `BKUserConfigAutoLock`).
**Default: OFF [builder/Garion call — flag for Jacob: a shipped-ON
default would trigger an unexpected location prompt at first connect for
existing users; OFF is the App-Store-safe default].**

Per-host storage: `BKHosts` new field
`NSInteger geoTrack` with coder key `@"geoTrack"` and enum

```objc
typedef NS_ENUM(NSInteger, BKGeoTrackMode) {
    BKGeoTrackInherit = 0,   // follow master switch (ssh/mosh: enabled)
    BKGeoTrackOn      = 1,
    BKGeoTrackOff     = 2,
} BK_SWIFT_NAME;              // follow BKMoshPrediction style (BKHosts.h:36-41)
```

Decode in `initWithCoder` (BKHosts.m:50-83), encode in
`encodeWithCoder` (:85-109), add to `initWithAlias`/`saveHost`
param plumbing (`BKHosts.m` save path around :236-344).
**v1 decision [builder call, Jacob may veto]: NOT added to the iCloud
`CKRecord` mapping** (`recordFromHost:`/`hostFromRecord:`,
BKHosts.m:421-452/454-486) — the production CloudKit schema lives
upstream, and `CKRecordSaveAllKeys` saves
(Settings/Network/BKiCloudSyncHandler.m:229-231) can fail in
production for unmapped fields, risking host-edit sync as a whole.
v1 keeps the per-host override device-local (E10); the PR description
flags CK adoption as an upstream follow-up. No ssh_config export
changes (not an ssh-config concept).

### 3. Hook points (ssh)

All inside existing files.

| # | Site | Action |
|---|------|--------|
| S1 | `ssh.swift` `start()` — after `"Connected to \(addr)"` / near `SSHPool.register(shellOn:)` (ssh.swift:209-212, :357) | if `geoAutoPolicyForHostAlias:` → `geoAutoAcquire`; store `bool _geoAcquired` on BlinkSSH instance |
| S2 | `ssh.swift` blocking-tunnel branch (`cmd.blocks`, tunnel lives in SSHPool) | same acquire with host alias; set `_geoAcquired` |
| S3 | `ssh.swift` `kill()` (ssh.swift:524-546) — the single choke point every disconnect funnels through (normal 338-342, failure 242-251, session exception 204-207) | if `_geoAcquired` → `geoAutoRelease`, `_geoAcquired = false` (token makes it exactly-once) |

Note S3 must fire once per S1/S2 even when `kill()` runs twice (libssh
exception then completion) — the `_geoAcquired` token provides that.

### 4. Hook points (mosh)

| # | Site | Action |
|---|------|--------|
| M1 | `mosh.swift` — single acquire at `moshMain(_: MoshParams)` entry (mosh.swift:246), reached by **both** the fresh path (:119-141 → mosh_main at :267) and the resume re-entry (:119-122, 259-260). Builder-check correction: the `MoshServerParams` guard (mosh.swift:232-235) exists only on the fresh path, so the alias must be carried in code — the fresh path sets a `geoHostAlias` property on the new `BlinkMosh` from the parsed `MoshCommand` (the alias is local to `main()`'s else-branch; `MoshParams` has no alias field); the resume instance leaves it nil. | if `geoAutoPolicyForHostAlias:geoHostAlias` (nil → E2 master default) → `geoAutoAcquire`; store token on BlinkMosh |
| M2 | `mosh.swift` — the single return of the mosh run (`main`/`moshMain` end, incl. natural end and kill) | if token && `!sessionParams.hasEncodedState` → release, clear token |
| M3 | `mosh.swift` — suspend capture path (`stateCallback`/suspend, mosh.swift:87-95, 500s-540s) | if token && `hasEncodedState` → release, clear token (suspend ≠ live) |

Token note (builder check ratified): state encode happens *before*
`mosh_main` returns (`stateCallback`/`onStateEncoded`,
mosh.swift:87-95, 542-548), so M3 releases at suspend-encode and M2 is
a harmless no-op afterwards; the token guarantees exactly-once release
per acquired run. Resume re-entry acquires fresh at M1 with a nil
alias (E2). Reconcile (R1) is the backstop against any residual drift.

### 5. Hook points (non-host long-lived commands)

| # | Site | Action |
|---|------|--------|
| C1 | `MCPSession._runCommand:` — before `ios_system(cmdline)` / right after the pid fork (MCPSession.m:~222), when the command word (first token of cmdline, matching ios_system dispatch) ∈ `{telnet, rlogin, nc, udptunnel}` (lowercased, exactly these four) | if `geoAutoPolicyForLongLivedCommand` → `geoAutoAcquire` ; set token |
| C2 | Same function — right after `ios_waitpid(_pid)` returns (MCPSession.m:~after 222) | if token → `geoAutoRelease` |

The list is a code-side constant; no plist 5th-element extension
(existing plist schema is a rigid 4-string array — ios_system.m:695-701).
Excluded by decision: `nslookup` (REPL but DNS-utility), all one-shots.

### 6. Reconcile (safety net)

| # | Site | Action |
|---|------|--------|
| R1 | Suspend/resume funnels: foreground (`sceneWillEnterForeground`, SceneDelegate.swift:156-163), resume (:169-184), background grace expiry (AppDelegate.m:178-202) and device lock (AppDelegate.m:161-176 → `suspendActiveMachines`, SceneDelegate.swift:233-257) | at each → `[GeoManager.shared geoAutoReconcile]`: if `_autoSessionCount == 0 && _autoTrackingActive && !_userTrackRequested && !_userLockActive` → stop |

R1 is deliberately conservative (it uses the counter, not a full
registry derive — Approach B was rejected); it only corrects the
"class ended but tracking on" failure mode, which is the
battery-sensitive one.

### 7. Settings UI

- Master switch: in `Settings/SettingsView.swift`
  `Section("Configuration")` (:154-191), add an inline `Toggle` row —
  do NOT mirror the Auto Lock row, which is a storyboard
  `RowWithStoryBoardId` (SettingsView.swift:175-181); inline Toggles
  exist elsewhere in the Settings SwiftUI files. Binding uses the
  class API `BKUserConfigurationManager.userSettingsValue(forKey:)` /
  `setUserSettingsValue(_:forKey:)` (.h:35-45), not a dictionary.
  Caption: "Keep location tracking active while remote sessions are
  live (background battery trade-off)". Toggling OFF calls
  `geoAutoFeatureToggledOff` (stops auto-owned tracking immediately;
  re-enable arms on next event).
- Per-host: in `Settings/ViewControllers/BKHosts/HostView.swift` SSH
  section (:536-550 area), add a three-way picker row "Auto Geo Track"
  (`Global default / On / Off`) modeled on
  `AgentForwardPromptPickerView.swift`; state loads from
  `host.geoTrack`, saves through `_saveHost()` → `BKHosts.saveHost(...)`
  (:708-741). Applies to both ssh and mosh usage of that host.

### 8. Edge-case semantics (all agreed or builder-marked)

- **E1 (Jacob, agreed):** mosh/scene suspend = not live; resume counts
  again. Suspend never produces a stop-restart race because M3 releases
  and M1 re-acquires as separate events.
- **E2 (Jacob, agreed):** cold-restored mosh has no alias → global
  default (master switch) governs; no per-host restore (N5).
- **E3 (Jacob, agreed):** `ssh -L/-N` blocking tunnels count as live
  connections (S2) — a tunnel is a real connection.
- **E4 [builder call]:** `geo lock` is user-owned: while
  `_userLockActive`, automation never stops tracking on release (rule 2)
  and never *overrides* state; after a lock trip (m:184-187 → stop),
  automation re-arms on the next acquire event.
- **E5 [builder call]:** manual `geo stop` while sessions are live
  suppresses auto re-arm until the next qualifying session boundary
  (not continuously re-asserted) — user intent wins immediately,
  next connection re-includes location.
- **E6 [builder call]:** master switch OFF ⇒ automation inert except
  `geoAutoFeatureToggledOff` cleanup; manual usage is untouched.
- **E7 [builder call]:** mixed sessions with conflicting per-host
  policies: each qualifies or not independently; the tracker is
  global, so "last qualifying session out" decides the stop.
- **E8 [builder call]:** acquire while tracking already user-owned:
  count still increments (needed for later correct stop accounting) but
  no state change occurs.
- **E9 [builder call — Jacob to confirm]:** the backgrounded story is
  process-level, consistent with Blink's existing suspend design: with
  tracking on, the process stays alive and ssh/tunnel sessions remain
  fully live while backgrounded; mosh children park at the grace
  suspend (≈5 min) or device lock exactly as they do today, the auto
  token releases at those suspend events, and resume re-acquires
  instantly from encoded state. The reconcile sites include the
  suspend funnels (R1). Without this reading the feature would appear
  to "stop working" ≈5 min after backgrounding a mosh session — the
  matrix (§9) is written with this semantics.
- **E10 [builder call, Jacob may veto]:** per-host override is
  device-local in v1 (no CloudKit field; §2 rationale, upstream
  follow-up).

### 9. Verification

Unit tests (pure logic, simulator-runnable; the `BlinkTests` target
was confirmed to exist with test files by the builder check — new test
code is co-located into an **existing** BlinkTests file per the
zero-pbxproj rule):

- policy: master off → no acquire; ssh inherit → on; per-host on/off;
  nil-alias → master only; command policy.
- counter: acquire→release cycles; user-track interplay (rules 2-5);
  toggle-off cleanup; reconcile no-op conditions.

Manual matrix (needs **real device** for backgrounding/location; the
simulator cannot background-keep-alive):

| Scenario | Expected |
|---|---|
| ssh connect (master on) | track on; menu Geo indicator on |
| ssh exits/`^D` | track off |
| ssh killed by network drop | track off |
| ssh connect with per-host Off | no track |
| mosh connect → app backgrounded within grace window | process stays alive; track on; ssh/tunnels fully live |
| mosh backgrounded past grace expiry / device lock (E9) | mosh parks (Blink's design), auto token releases; track continues only if ssh/tunnel still live; foreground resume re-acquires instantly |
| mosh suspend (ESC + scene suspend) then resume | release on suspend, acquire on resume; track on while resumed |
| mosh final disconnect | track off |
| kill Blink during live mosh (cold restore next launch) | restored session: track follows master default |
| `ssh -N -L` tunnel running | track on; tunnel torn down → off |
| `telent`→`telnet` (list) / `nc -l` / `udptunnel` | per master switch |
| manual `geo track` → sessions end | tracking persists (G4) |
| manual `geo stop` with live ssh | stops now; next connect re-arms (E5) |
| master switch off | automation never touches tracking (E6) |
| `geo lock 10m` then sessions end | lock behavior unchanged/protected (E4) |

### 10. Build/verify runbook (fork CI first; rented Mac for device work)

Prepared entirely on this machine. Two validation lanes, cheapest first.

**Lane 1 — free compile gate via Jacob's fork's GitHub Actions (no Mac):**
Upstream CI (`.github/workflows/build.yml`, `on: [push]`, macOS runner)
does exactly: checkout with submodules → `./get_frameworks.sh` (= `cd
xcfs && swift package resolve`) → `./get_resources.sh` (vim runtime)
→ `cp template_setup.xcconfig developer_setup.xcconfig` →
`xcodebuild -project Blink.xcodeproj -scheme BlinkTests -sdk
iphonesimulator -destination 'platform=iOS Simulator,name=iPad Air (5th
generation)' test`. Fork the repo publicly, push
`feat/geo-auto-track`, enable Actions on the fork (public repos get
free macOS minutes). Caveats:
- the workflow pins `Xcode_15.0.app` via `xcode-select`; if the pin
  fails on the runner, tweak it on the fork branch only — never PR a
  CI change alongside a feature;
- tests must be co-located inside an **existing** `BlinkTests/` file
  (zero-pbxproj rule) so the lane also exercises them;
- `on: [push]` does NOT fire for fork PRs at upstream — upstream CI
  runs only on their own branches. The fork's Actions is our gate.
- Verify the BlinkTests scheme compiles the app target transitively
  (host app setting); if not, the lane still compiles everything it
  links — note findings for lane 2.

**Lane 2 — rented Mac (hostmyapple, next week) for device work** (the
only way to validate background-location keep-alive and real
ssh/mosh): follow upstream README "Build" exactly, which the CI
mirrors:

1. Push branch to Jacob's fork; on the Mac:
   `git clone --recursive <fork> && cd blink && git checkout
   feat/geo-auto-track`, then `./get_frameworks.sh && \
   ./get_resources.sh` and
   `rm -rf Blink.xcodeproj/project.xcworkspace/xcshareddata/`.
2. `cp template_setup.xcconfig developer_setup.xcconfig` and set the
   Apple developer id (README Build steps 0-5; disable iCloud / Push
   Notifications / Keychain Sharing capabilities if no paid account —
   feature adds no capabilities, so this stays optional).
3. Simulator: run the BlinkTests scheme as in lane 1.
4. Device: build & run; execute the manual matrix (§9) —
   backgrounding, mosh suspend/resume, cold restore, tunnels
   (background-location needs a device, not a simulator).
5. Capture failures verbatim into
   `docs/superpowers/specs/geo-auto-track-mac-notes.md` rather than
   debugging ad hoc — fixes stay small because every change lands in
   existing, named files.

**Upstream PR conventions (derived — no CONTRIBUTING.md or PR template
exists; `.github/` holds only an issue template + this CI):**
- Default branch is `raw`; PRs target it (feature branches merged to
  `raw`, e.g. `Merge branch 'blink-machine' into raw`).
- Commit subjects: short, imperative, plain — **no `feat:`/`fix:`
  type prefixes** in their history ("Reset terminal modes on exit",
  "iPhone Duo support"). Our upstream-bound commits follow that.
- Release/versioning and changelog commits are maintainer-driven
  (`v18.7.2 build 2065`, README changelog link) — a feature PR does
  not touch `CHANGELOG*` or version files.
- New code inherits the existing GPL-3.0 headers (no new files → no
  header concerns; `files_header.sh` exists only for their own file
  creation flow).
- PR hygiene: code-only diff (our design docs stay on the local
  feature branch and are stripped from the PR prep branch), small
  atomic commits that each build, feature branch name does not matter
  (suggest branch `geo-auto-track`-style naming if renaming for the
  PR: `auto-geo-track`).

### 11. Later work (explicitly out of scope now)

- Persisting host alias into mosh restore params to give cold restores
  per-host policy (N5).
- A "track only while backgrounded" refinement (foreground app needs no
  keep-alive cost) — not needed while accuracy is low and trips are rare.
- Menu/Settings surfacing of the current live-session count.

## What's left to the builder

- Exact insertion order/guard details at S1-S3, M1-M3, C1-C2, R1
  (token plumbing per file listed above).
- Swift bridging details for the new `GeoManager` ObjC API
  (existing `Blink-bridge.h` import pattern).
- BKHosts save-path plumbing details (`initWithAlias` etc.).
- Any incidental compile errors — ordinary drift, fix in place.
- No changelog/version edits (§10 conventions: maintainers drive both;
  `CHANGELOG.old.md` is frozen history and no `CHANGELOG.md` exists on
  `raw`).

## Open items for Jacob (after builder check)

1. **E9 — the backgrounded-mosh reading (§8):** process-level
   protection consistent with Blink's existing suspend design (ssh/
   tunnels fully live while backgrounded; mosh parks at the ≈5-min
   grace suspend or device lock and resumes instantly; the feature
   does NOT fight that pipeline). Confirm — it shapes the matrix and
   the release-note promise.
2. **Master-switch shipped default OFF** (safe: no surprise location
   prompt at first connect for existing users). Confirm or override.
3. **E10 — per-host override device-local in v1** (CK field adoption
   left as an upstream follow-up). Veto if you want CK sync now.
4. Builder-marked calls E4/E5/E7/E8 — veto anything that reads wrong.
