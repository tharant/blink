# TestFlight prep — Blink combo branch (bash shell + geo auto-track)

Personal-account TestFlight distribution of `feat/bash-geo-combo` for
Jacob's own / family devices only. Script: `scripts/testflight.sh`
(fork-only commit). Design/verification notes for the features:
`2026-12-18-blink-bash-shell-design.md`, `2026-12-11-geo-auto-track-design.md`,
`bash-shell-mac-notes.md`, `geo-auto-track-mac-notes.md`.

## What the repo already gives us

- `template_setup.xcconfig` → `developer_setup.xcconfig` (git-ignored)
  supplies `TEAM_ID`, `BUNDLE_ID`, `GROUP_ID`, `CLOUD_ID`,
  `KEYCHAIN_ID1` as the project-level base configuration.
- `Release` already compiles with
  `SWIFT_ACTIVE_COMPILATION_CONDITIONS = BLINK_PUBLISHING_OPTION_TESTFLIGHT`
  (`template_setup.xcconfig`) — the TestFlight publishing option is
  designed in.
- Blink app target (and 3 auxiliary targets) hardcode
  `DEVELOPMENT_TEAM = A2H2CL32AG`; the script overrides
  `DEVELOPMENT_TEAM="$TEAM_ID"` on the xcodebuild command line (command
  line beats pbxproj settings).
- TestFlight needs the App Store Connect app record + API key (below);
  nothing besides IDs is stored in the repo.

## One-time setup (when the $99 account / team ID is ready)

1. **App Store Connect API key** (headless signing + upload):
   App Store Connect → Users and Access → Integrations → App Store
   Connect API → Team Keys → create key (App Manager or Admin role).
   Download the `.p8` once; note **Key ID** and **Issuer ID**.
2. **App record**: App Store Connect → Apps → + → New App.
   - Platform iOS, name e.g. `Blink Combo`, SKU e.g. `blink-combo-1`.
   - Bundle ID: use the script's `BUNDLE_ID` (default `net.tharant.blink`).
     If the bundle ID isn't listed yet, the first automatic-signing
     archive run (`-allowProvisioningUpdates`) registers the App ID and
     its derived identifiers; the App record can then be created, or
     create the App ID in the developer portal first.
3. **Testers** (personal/family devices only):
   - *Internal testing* (no Beta App Review, installs immediately):
     App Store Connect → Users and Access → add each family Apple ID as
     a user (App Manager/Developer role); they accept the invite, install
     the TestFlight app, and see builds assigned to the internal group.
   - *External testing* (public link / up to 10k emails): add an external
     group with family emails and a public link; the **first build**
     requires Beta App Review (usually hours–a day). Internal is quicker
     for a handful of devices.

## Build + upload

On a Mac with Xcode and rustup (the rented RunMac mini works):

```bash
git fetch origin feat/bash-geo-combo && git checkout feat/bash-geo-combo
export TEAM_ID="XXXXXXXXXX"            # 10-char Team ID
export BUNDLE_ID="net.tharant.blink"   # must match the App Store Connect app
export ASC_KEY_PATH="$HOME/AuthKey_XXXX.p8" ASC_KEY_ID="XXXX" ASC_ISSUER_ID="uuid"
./scripts/testflight.sh
```

The script:
- writes `developer_setup.xcconfig` from the template with the IDs,
- ensures frameworks/resources/xcframework are built,
- patches a **temporary** copy of `Blink/Blink.entitlements` (restored on
  exit) — see capability notes,
- archives **Release** with automatic signing + App Store Connect auth,
- exports with `destination=upload` to App Store Connect (build number
  defaults to a UTC timestamp; override with `BUILD_NUMBER=…`).
- `SKIP_UPLOAD=1` exports an `.ipa` only (manual Transporter upload).

After upload: App Store Connect → TestFlight → wait for "Processing
complete", add the build to the internal group, testers install via
TestFlight.

## Personal-team capability notes (hardcoded in upstream entitlements)

| Entitlement | Handling |
|---|---|
| `com.apple.developer.web-browser` | Requires Apple approval (default-browser entitlement). **Script strips it by default** (`KEEP_WEB_BROWSER=1` to keep). Not needed for our features. |
| iCloud (`iCloud.$(CLOUD_ID)`, CloudKit, CloudDocuments, ubiquity) | Automatic signing creates/assigns the container for the team (`iCloud.net.tharant.blink`). If container provisioning blocks archive/export, rerun with `STRIP_ICLOUD=1` (local-only; sync features unused for these tests). |
| Push (`aps-environment=development`) | Xcode's distribution export typically substitutes the production value from the App Store profile. If export rejects it, rerun with `STRIP_PUSH=1`. |
| Associated domains (`webcredentials:blink.sh`) | Not account-gated; harmless for the test build. |
| Keychain access group / App Groups | Derived from `KEYCHAIN_ID1`/`GROUP_ID` (= `BUNDLE_ID` default); automatic signing creates them under the team. Extension (`BlinkFileProviderExtension`) uses its own entitlements file and the same `GROUP_ID`/`KEYCHAIN_ID1` vars. |
| Location / network / bluetooth / fonts | Standard, auto-provisioned. |

If signing still complains, the fallback is to open the project once in
Xcode on the Mac (Signing & Capabilities → pick the team) and archive from
there; the script is the scripted path, not the only one.

## What to test on device after install

- Both features ship **OFF** by default: Settings → Configuration →
  **Auto Geo Track** and **Local Shell: Bash** toggles.
- Feature matrices: `bash-shell-mac-notes.md` (REPL, pipelines/`$()`,
  rc aliases, scripts, host-bridge commands, exclusions, Ctrl-C) and
  `geo-auto-track-mac-notes.md` (auto track on ssh/mosh/tunnels, mosh
  suspend/resume, cold restore, battery idle).
- Combo-specific smoke: enable both toggles; ssh session auto-starts geo
  track while bash local tab is open; closing bash tab does not stop geo
  tracking while the ssh session is still live.
