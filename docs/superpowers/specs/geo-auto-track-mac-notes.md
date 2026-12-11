# Geo Auto Track — device verification notes (cloud Mac)

Fill failures verbatim here during the rented-Mac session; fixes land as
small commits on `feat/geo-auto-track` (every change is co-located in
existing files — no pbxproj churn expected).

## Setup (upstream README Build + spec §10 lane 2)

- [ ] `git clone --recursive <fork> && cd blink && git checkout feat/geo-auto-track`
- [ ] `./get_frameworks.sh && ./get_resources.sh`
- [ ] `rm -rf Blink.xcodeproj/project.xcworkspace/xcshareddata/`
- [ ] `cp template_setup.xcconfig developer_setup.xcconfig` (set Apple dev id)
- [ ] Simulator: `xcodebuild -project Blink.xcodeproj -scheme BlinkTests
      -sdk iphonesimulator -destination 'platform=iOS Simulator,name=iPad Air
      (5th generation)' test` — `GeoAutoTests` must be green locally too
- [ ] Device build & run (background-location needs a device, not a simulator)

## Manual matrix (spec §9 — E1-E10 semantics)

Prereq: enable Settings → Configuration → **Auto Geo Track** (master) and
grant location permission (When-in-Use).

- [ ] ssh connect (master on) → Geo quick-action menu shows tracking ON
- [ ] ssh exits (`^D`) → tracking OFF
- [ ] ssh killed by network drop (airplane-mode toggle) → tracking OFF
- [ ] host with per-host **Off** → ssh session does not start tracking
- [ ] host with per-host **On** → ssh session tracks even after… (no-op check) ON
- [ ] mosh connect → app backgrounded within grace window → process alive, track ON,
      ssh stays fully live
- [ ] mosh backgrounded past grace expiry / device lock (E9) → mosh parks,
      token releases; if no ssh live → track OFF; foreground resume re-acquires
- [ ] mosh ESC-suspend then resume (E1) → release on suspend, acquire on resume
- [ ] kill Blink during live mosh; relaunch → cold restore: resume instance has
      no alias, tracking follows master default only (E2)
- [ ] `ssh -N -L` tunnel live → track ON; teardown → OFF
- [ ] `telnet host` / `nc -l 9999` / `udptunnel` → ON (master on); any exit → OFF
- [ ] master OFF + `telnet` → no tracking at any point
- [ ] manual `geo track` → sessions end → tracking PERSISTS (G4)
- [ ] manual `geo stop` with live ssh → stops now; next connect re-arms (E5)
- [ ] `geo lock 10m` + sessions end → lock behavior unchanged/protected (E4)
- [ ] master switch OFF mid-session (toggle in Settings) → auto-owned track stops
      immediately; user-owned track persists (E6)
- [ ] Battery check: Settings → Battery, ~15 min idle with no sessions → Blink
      near-zero battery (the goal this feature exists for)

## Known items to observe

- **Parked micro-race (mosh M2/M3 token):** suspend racing the final return can
  theoretically double-release; clamped, and the only realistic interleave ends
  the machine anyway. If the suspend/resume rows above ever show tracking stuck
  ON or OFF wrongly, this is the first suspect.
- **v1 device-local override:** iCloud host rebuild resets per-host geoTrack to
  Inherit (E10). If Jacob wants it synced upstream, that is a CK schema follow-up
  for the maintainers, noted for the PR description.
- iOS permission is When-in-Use only; if background tracking proves unreliable
  on-device (spec flagged Always as uncertain), record the iOS version + symptom
  verbatim — do NOT add permission strings ad hoc.
