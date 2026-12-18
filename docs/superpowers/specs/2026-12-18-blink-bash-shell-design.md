# Design: Bash Shell in Blink (in-process, bash-compatible)

- **Date:** 2026-12-18
- **Branch:** `feat/bash-shell` (off `raw`, the repo's default branch)
- **Status:** draft — pending builder check + Jacob's approval
- **Author:** Garion (agent) with Jacob (owner)
- **Related:** geo auto-track spec `docs/superpowers/specs/2026-12-11-geo-auto-track-design.md`
  (separate feature, separate branch)

## Intent and why

Jacob wants a full, usable Bash environment inside Blink: an interactive
shell he can customize (`.bashrc` aliases, functions, prompt), run
scripts from, with **pipelines, `$()`, subshells** and the usual bash
language features, and with Blink's registered host commands callable
from it (scripts know they run on Blink's `ios_system` "host" — no
`/proc`, no real processes). Preference stated: **Bash 5 semantics**.

Three paths can deliver that (surveyed 2026-12-18; see §Research memo):
1. Real GNU Bash 5 on WASIX (Wasmer runtime) — no viable iOS runtime.
2. **In-process bash-compatible interpreter — `bashkit` (chosen).**
3. GNU Bash 5 port with a custom fork shim over ios_system (deferred,
   revisit note kept).
4. Emulated Linux userland, iSH-style, running stock Bash 5 (deferred,
   revisit note kept).

**Jacob chose option 2** (2026-12-18) "willing to try #2, with a note
about the research so we can revisit #3/#4 later". This document is
that note plus the buildable design.

**Known accepted compromise:** bashkit is bash-*compatible*, not GNU
Bash. Its own docs target substantial POSIX/bash language compliance
(231 builtin command names; pipelines, `$()`, arrays, functions,
aliases, coproc, process substitution, redirections, here-docs, traps),
and the sibling `bash-web` project (bashkit-derived engine) scores 78.2%
of Oils' builtins-only GNU-bash corpus. Scripts that depend on GNU Bash
5 exactness can miss. That is the price of fitting Blink's no-fork
sandbox; options 3/4 are the escape hatch if it bites.

## Findings / constraints (recon 2026-12-18)

- **Blink's local shell today:** `MCPSession` (`Sessions/MCPSession.m`)
  runs a `blink> ` prompt loop; each command line is executed through
  `ios_system()` on a forked-ish pthread (`ios_fork`/`ios_waitpid`,
  `ios_setStreams`). There is no bash anywhere in Blink.
- **`ios_system` is a prebuilt xcframework** pulled by
  `xcfs/Package.swift:31-33` (`blinksh/ios_system` release zip). The
  `Frameworks/ios_system` submodule source is reference material, not
  what compiles into the app. **Consequence:** new host commands are
  added on the Blink side — `Resources/blinkCommandsDictionary.plist`
  maps command names to **MAIN-bundle functions** in the app (like
  `geo_main` in `Blink/Commands/geo.m` or `blink_ssh_main` in
  `Blink/Commands/ssh/ssh.swift`). No ios_system rebuild needed.
- **wasm3 is vendored but unwired.** `Frameworks/ios_system/wasm3` (with
  `source/m3_api_wasi.c`) exists in the submodule, and
  `ios_system.m:2667-2781` contains inert plumbing that rewrites a PATH
  `.wasm` executable into a `wasm` command — but **no command named
  `wasm` is registered anywhere** (grep across plists and Blink
  sources: zero hits). There is no wasm execution path in Blink today.
- **`bashkit-wasm` cannot run on wasm3.** It is a `wasm-bindgen` JS
  module; its README says explicitly it runs in JS hosts and "**not** a
  non-JS/WASI wasm runtime (`wasmtime`, `wasmer`)". The embeddable
  artifact is therefore bashkit's **native library** (Rust crate / C
  ABI), not a `.wasm` module.
- **bashkit embeddable surface** (upstream `everruns/bashkit`, MIT,
  462★, active as of 2026-12-18):
  - Rust crate `bashkit` (async tokio; in-process interpreter; builtins
    registry, `BuiltinRegistry`, for host commands; `InMemoryFs`,
    `RealFs`/mounts; snapshots, resource limits).
  - Experimental C ABI `crates/bashkit-capi` (`libbashkit`): `create_default`/
    `create_json` (config: profile `hardened|standard|interactive`, env,
    files, cwd, allowed mounts, limits), `execute`, `execute_streaming`
    (byte callback → terminal streaming), `cancel`/`clear_cancel`
    (thread-safe, cooperative at command boundaries), `read/write_file`,
    `mount` (needs `realfs-mounts` capability + `allowed_mount_paths`
    allowlist). **No custom-builtin registration in the C ABI** —
    host-command callbacks need a thin Rust shim crate over the base
    `bashkit` crate (we plan that anyway; see §Design).
  - Interactive `Terminal` (line editor, vi keys, full-screen vi/less)
    exists in the wasm/JS documentation. Its availability in the Rust
    crate / C ABI is **unverified** — v1 does not depend on it (see D4).
  - Not GNU Bash — see "accepted compromise" above.
- **ios_system's native shell has partial `popen`-based pipe support**
  (`ios_system.m:2364-2405`, `|`, `|&`, `&|`) — the existing `blink>`
  fallback is not pipeline-less, but it is not bash. Untouched by this
  feature.
- **Build-system note:** unlike geo auto-track, this feature *does*
  add files and a linked native library, so **`project.pbxproj` edits
  are expected** (add `BashShell/` Swift file(s), the `bash` command
  source, the static lib). Accepted for this project; keep the pbxproj
  deltas minimal and mechanical (same discipline as before: no new
  targets, no new frameworks beyond the linked lib).
- **Rust toolchain:** `rustup`/`cargo` are present on the dev host
  (aarch64-unknown-linux-gnu), so the shim crate's logic is unit-testable
  **on Linux** before any Mac time; iOS targets
  (`aarch64-apple-ios`, `aarch64-apple-ios-sim`, `x86_64-apple-ios`)
  are added on the Mac/CI.

## Goals

- G1. Interactive bash-compatible local shell with pipelines, `$()`,
  subshells, redirection/here-docs, variables/arrays, functions,
  aliases, control flow, `source`, traps, arithmetic.
- G2. Dotfiles & user options: `~/.bashrc` loaded at shell start
  (aliases, functions, prompt, PATH); scripts runnable from files in
  Blink's filesystem; `bash script.sh` and `bash -c '…'`.
- G3. Host command bridge: Blink/ios_system commands not implemented by
  bashkit are callable from bash (synchronous, captured stdio + exit
  code) — "scripts aware of the ios_system host".
- G4. Swap-in without breaking existing behavior: a Settings toggle
  makes new local sessions start Bash instead of the `blink>` MCP loop;
  OFF = exactly today's Blink. `bash` command remains available either
  way (nested/one-off).
- G5. Streaming terminal output; Ctrl-C cancels the running command
  (cooperative cancel); `exit` ends the shell (closes session in swap
  mode; returns to `blink>` when `bash` was invoked from it).
- G6. Sensible, documented limitations; no new permissions/capabilities.

## Non-goals

- N1. GNU Bash 5 binary/semantic parity (see compromise; revisit
  options 3/4 in the memo).
- N2. Real processes, `fork`/`exec`, job control (`&` works as
  bashkit's in-process task, but `fg`/`bg`/job tables are not OS jobs),
  signals beyond cooperative cancel, `ulimit` enforcement beyond
  bashkit limits.
- N3. Running interactive/TUI host commands (`ssh`, `mosh`, `vim`,
  `telnet`, `rlogin`, `scp`, `sftp`, anything needing the terminal while
  running) *inside* bashkit in v1 — the bridge is buffered/captured-IO. Phase-2
  handoff idea: a bash builtin that parks bashkit, hands the terminal
  to an ios_system command, and resumes after. Documented limitation in
  v1: use `blink>`/host tabs for those.
- N4. wasm3 / `.wasm` execution, rebuilding `ios_system.xcframework`.
- N5. Changing remote `ssh`/`mosh` sessions (they stay as they are).
- N6. CloudKit sync of new settings (n/a — single-device like
  `BKUserConfigurationManager` keys).
- N7. Replacing bashkit's native builtins with host binaries for core
  utils (`ls`, `cat`, `grep`, …): bashkit builtins win; host bridge
  covers only commands bashkit does not implement (see D5).

## Anti-goals (failure conditions)

- A1. Toggle OFF changes anything at all about current Blink behavior.
- A2. A host bridge command blocks forever / leaks a thread or pipe.
- A3. A script's output arrives only at command end when the command
  streams (streaming path must be used for the REPL).
- A4. Silent crashes in the Rust/C boundary (no unwind across FFI;
  panics/memory managed by bashkit's ABI contracts).
- A5. Shipping without surfacing the compatibility/limitation notes.

## Approaches considered

### Chosen: in-process bashkit, embedded natively via a thin Rust shim

```
Blink (Swift/ObjC) ── C ABI ──► libblinkbashkit.a (Rust shim crate over bashkit)
   │  BashSessionController            │  create/execute_streaming/cancel
   │  feeds input, streams output     │  host-command custom builtins ── callback ──► Blink
   └── TermDevice / MCPSession                    (runs ios_system command, captured stdio)
```

Why a shim crate instead of raw `bashkit-capi`:
1. C ABI lacks custom-builtin registration (host bridge needs it);
2. we control config/limits/mounts and the callback trampoline in one
   Rust surface, and can pin/bashkit-version-gate the API in one place;
3. Rust logic (bridge semantics, config building, limits) is testable
   on Linux with `cargo test` before a Mac is involved.

Rejected sub-variants:
- `bashkit-wasm` on wasm3 — impossible (JS-only wasm-bindgen module).
- `bash-web`/Waffle kernel — browser/TS-host kernel, no iOS embed path,
  pre-1.0, 0★.
- Own bash-like interpreter — weeks of work for less compatibility.

### Revisit paths (see §Research memo)

- Option 1: GNU Bash 5.2 WASIX binary — needs Wasmer/WASIX runtime on
  iOS (no evidence of support; JIT-restricted platform).
- Option 3: native GNU Bash 5 port + custom fork/pipe/exec shim over
  ios_system's thread-based command runner (ios_system already has
  `pipe()`-backed popen).
- Option 4: emulated Linux userland (iSH-style CPU emulation) running
  stock Alpine Bash 5.

## Detailed design

### D1. Rust shim crate — `BashShell/blink-bashkit/` (new)

- Cargo crate `blink-bashkit` depending on a **pinned** `bashkit`
  version (pin exact `=x.y.z`; record license MIT + commit in
  Cargo.lock). `crate-type = ["staticlib"]` for iOS, plus `rlib` so
  `cargo test` runs on Linux.
- C header `BashShell/include/blink_bashkit.h`:
  - `blink_bash_create(config_json, host_cb, out_cb, out_ctx, out_err)`
    (`out_ctx` is overloaded: same pointer is `out_cb` ctx and `host_cb`
    `user_data`; NULL passes through)
  - `blink_bash_execute(handle, script, script_len, out_exit_code, out_err)`
    (shim streams through `out_cb`; see plan for the final ABI)
  - `blink_bash_last_exit_requested(handle)` (additive: whether the last
    execute took the shell `exit` control flow)
  - `blink_bash_cancel(handle)`
  - `blink_bash_free(handle)`
  - `blink_bash_version()` (for the pinned version check)
- **Host-command callback contract** (C): callback receives
  `(user_data, name, argv[], argc, stdin_bytes, cwd, out_result_ptr)` —
  Blink implements it synchronously: run the ios_system command with
  captured streams, fill `{stdout, stderr, exit_code}`, return status.
  The Rust side registers bashkit custom builtins for every name in the
  config's `host_commands` array *that bashkit does not already own as a
  builtin*; each builtin invokes the callback and maps the result to
  bashkit's `ExecResult` (nonzero exit → status, not an exception).
- Unwind safety: no panics across FFI (bashkit C ABI contract; shim
  wraps its own code with `catch_unwind` → error struct).
- `scripts/build-bashkit.sh` (new): installs/checks rust targets
  (`aarch64-apple-ios`, `aarch64-apple-ios-sim`), `cargo build
  --release` → `lipo`/`xcodebuild -create-xcframework` →
  `BashShell/build/blink-bashkit.xcframework` (or static `.a`
  per-arch; builder's call — keep one path in the repo script so CI and
  the Mac run the same command). Linux dev lane: `cargo test` only.

### D2. Blink shell session — `BashSessionController` (new Swift, `BashShell/`)

- Owns a `blink_bash` handle per active bash shell.
- **Lifecycle (swap mode):** when the `localShellBash` setting is ON
  and a local session starts, `MCPSession` (or the session bootstrap)
  routes to `BashSessionController` instead of the `blink> ` loop.
  `exit`/EOF ends the session like `exit` in MCP does today; a fresh
  tab starts a fresh shell (no persistence across tabs in v1).
- **Lifecycle (`bash` command mode):** the `bash` command (D3) starts
  the same controller inside the current session; on `exit`, control
  returns to `blink>` (MCP prompt resumes) — i.e. nested shell.
- **Input:** v1 uses Blink's existing device readline line input
  (prompt written by the controller: default `\w$ ` or from rc; user
  can set `PS1`). Rationale: zero dependency on bashkit's native
  Terminal API (unverified in Rust crate); trade-off: bash's own
  readline/tab-completion/vi-mode is not present in v1 — line editing
  is Blink's. [builder call, flagged for phase 1.5: port bashkit
  Terminal (line editor + full-screen vi/less) behind the same shim
  if the crate exposes it.]
- **Output:** `blink_bash_execute_streaming` callback writes chunks to
  the session's terminal stream as they arrive (streaming, A3); no
  end-of-command buffering in the REPL.
- **Cancel:** device raw-mode Ctrl-C (`^C`) during a running command →
  `blink_bash_cancel`; the command aborts at the next command boundary,
  prompt returns; cancel flag cleared before next input.
- **Startup:** build config JSON (D6), create handle, load `~/.bashrc`
  via mounted FS if it exists (execute silently — errors print, like
  bash), then prompt loop.

### D3. `bash` command registration (host-visible)

- New entry in `Resources/blinkCommandsDictionary.plist`
  (`bash` → MAIN `blink_bash_main`, same shape as `geo`), implemented
  in `BashShell/BashCommand.m` (or the Swift bridge file):
  - `bash -c 'script'` — run script, stream output, exit with its code.
  - `bash script.sh [args…]` — read file through the mounted FS, run.
  - `bash` alone — interactive nested bash (D2).
  - `--version`/`-h` — print the shim/bashkit version string + short
    capabilities note.
- Works from `blink>` (always) and from inside bash (nested instance
  allowed? v1: allow, each has its own handle; guard against runaway
  recursion is user's problem, same as real bash).

### D4. Interactive line editor scope (v1 boundary)

- v1 = Blink readline for input + streaming output + cooperative
  cancel. No bash readline features (completion, history expansion,
  reverse search) in v1; `history` builtin and `fc` exist inside
  bashkit.
- Phase 1.5 (if wanted): bashkit `Terminal` (line editor/vi/less)
  wrapped through the shim → controller feeds keystrokes, renders
  escape sequences via the terminal (Blink already renders VT).
  Tracked as later work, not part of v1 acceptance.

### D5. Host command bridge (ios_system commands from bash)

- **Mechanism:** Blink supplies `host_commands` (names of registered
  Blink/ios_system commands that bashkit does not implement natively —
  e.g. `curl`, `geo`, `code`, …; builder computes the exact list at
  runtime from the two live command dictionaries
  (`commandDictionary.plist`, `blinkCommandsDictionary.plist`;
  `extraCommandsDictionary.plist` is not loaded with `sideLoading=false`,
  so `python3`/`lua` are not bridged) minus bashkit's builtin set, with an
  explicit exclusion list = interactive commands).
- **Execution in Blink (Swift/ObjC callback):** mirror
  `MCPSession._runCommand`'s proven bracket: duplicate `_device.stream`,
  `ios_setStreams`, write captured stdin into the command stream or a
  temp file (builder pins the stdin path), `ios_fork()`,
  `ios_system(cmdline.UTF8String)` with quoted argv joined shell-safe,
  `ios_waitpid(_pid)`, read captured stdout/stderr from the pipe/temp
  files, free, return `{stdout, stderr, exit_code}`.
- **Interactive exclusion (N3):** `ssh`, `mosh`, `vim`, `telnet`,
  `rlogin`, `scp`, `sftp` and any command that needs live terminal control
  are rejected by the bridge with a clear message ("run this from Blink's
  command prompt or a host tab", exit 126) — buffered IO is wrong for
  them; phase-2 handoff is out of scope. The exclusion set is one shared
  helper (host_commands removal + `excluded_interactive` + bridge guard);
  `bash` is excluded from `host_commands` only so bashkit's virtual
  `bash -c`/script builtin keeps working.
- Precedence note: bashkit's shell function → special builtin →
  custom builtin → baked-in builtin. Because custom builtins *can*
  override baked-ins, Blink must not register names that bashkit
  already handles for core utils (`ls`, `cat`, `grep`, `sed`, `awk`,
  …) — bashkit builtins serve those against the mounted FS.

### D6. Filesystem, env, config

- **Mounts:** mount Blink's session home (the same directory ios_system
  commands see as `$HOME`; builder pins exact `BlinkPaths` value) as
  `/home/blink` or directly as the shell's home, read-write, via
  `bashkit_mount` + `allowed_mount_paths` (bashkit refuses home trees
  unless the root is allowlisted explicitly — configure it exactly).
  Also mount the app tmp dir. VFS paths outside mounts stay in-memory.
- **Config JSON:** profile `interactive`; `cwd` = home; `env` seeded
  from the session environment (HOME, PATH, LANG/LC_*, TERM, TZ,
  Blink's exported vars) and `BLINK_BASH=1` marker so scripts can
  detect the environment; `username`/`hostname` = "blink"; limits:
  interactive-friendly (output streaming means no small truncation;
  parser/loop limits generous — builder picks numbers from bashkit
  docs and pins them in one config builder).
- **Dotfiles:** default rc path `$HOME/.bashrc` (configurable via
  `BLINK_BASH_RC` env for experiments [builder call]); loaded at REPL
  start only (not for `bash -c` / script runs — matches "non-interactive
  bash doesn't read .bashrc" convention; document it).
- **User options:** the only new persisted option is the Settings
  toggle. Everything else is user-editable via `~/.bashrc`/env (that is
  the point of the feature).

### D7. Settings UI

- `BKUserConfigurationManager`: new key
  `extern NSString *const BKUserConfigLocalShellBash = @"localShellBash";`
- `Settings/SettingsView.swift` `Section("Configuration")`: inline
  `Toggle("Local Shell: Bash", isOn:)` with caption "New local sessions
  start with a bash-compatible shell instead of blink> (experimental)".
  Default OFF (missing key = OFF via `userSettingsValueForKey:`).
  Toggle changes affect new sessions only; existing sessions untouched.

### D8. Error handling & limits

- Bridge failures return stderr text + exit code 1 to the script (no
  crash, no hang).
- `blink_bash_create` failure → controller falls back to `blink>`
  prompt with a visible error (never bricks a session).
- Resource limits from bashkit config bound runaway scripts; cancel
  remains the user break-glass.

## Testing & verification

1. **Linux (no Mac needed):** `cargo test` in `BashShell/blink-bashkit`
   — shim unit tests: config JSON building, host-command trampoline
   with a fake callback (argv/stdin/exit-code/stdio mapping, missing
   command, interactive-exclusion list), streaming callback chunk
   delivery, cancel flag → cancelled result. Also a semantics smoke
   suite driving bashkit directly: pipelines (`a | b`), `$()`,
   subshells, arrays, functions, aliases from an rc script, `source`,
   redirections/here-docs, `set -e &&`/`||`, exit codes.
2. **Fork CI (macOS):** fork-only workflow additions: rustup + iOS
   targets + `scripts/build-bashkit.sh` + existing `BlinkTests`
   (new Swift/ObjC compile gate). Compile gate only — no device.
3. **Cloud Mac / device manual matrix** (later, in a `mac-notes` file
   like geo's): Settings toggle ON → new tab is bash; prompt; `ls`,
   `echo $((1+2))`; `false | true` etc. pipelines streaming (slow
   producer streams); `$(…)`; `alias ll=…` + `ll` from `~/.bashrc`;
   function def; `bash -c 'echo hi | tr a-z A-Z'`; `bash script.sh`
   with args; host command bridge (`curl --version`, a `geo current`
   call); interactive command rejection message (`ssh host` from
   inside bash); Ctrl-C cancels `sleep 100`; `exit` closes session
   (swap) / returns to `blink>` (`bash` command); toggle OFF → old
   behavior byte-for-byte; nested `bash` inside bash; memory/battery
   sanity with a long session.
4. **Regression:** all existing BlinkTests must stay green (fork CI).

## Build/runbook notes (cloud Mac / CI)

- CI: add to the fork-only workflow steps: install rustup stable,
  `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`,
  run `scripts/build-bashkit.sh` before `xcodebuild test`. Cache
  `~/.cargo` + `BashShell/target`.
- Mac: same script + open `Blink.xcodeproj` (pbxproj changes for the
  new files/lib land with the feature commits, mechanical only).
- Rust crate count/time: bashkit is a moderately-sized Rust workspace;
  first CI build may take several minutes (cache afterwards). The
  `bashkit` crate pulls tokio (current-thread usage).

## What's left to the builder

- Pin the exact bashkit version and verify the pinned crate's API
  (`BuiltinRegistry` + `BuiltinContext`/`ExecResult` signatures, cancel
  semantics, mount/allowlist config keys, streaming limits) — the C ABI
  header above is from `main` as of 2026-12-18 and may drift.
- Check whether the Rust crate exposes the interactive `Terminal`
  (documented for wasm); if trivially wrappable, note for phase 1.5 —
  do not build it in v1.
- Exact `BlinkPaths` home/tmp values, env seed list from MCPSession,
  host-command name computation + interactive exclusion list, stdin
  handoff mechanics for the bridge (temp file vs pipe), quoted-argv
  joining.
- pbxproj edits (new Swift/ObjC files, linked static lib/xcframework).
- `mac-notes` file for this feature (mirror geo's) before device run.

## Research memo — deferred paths (revisit later)

Recorded 2026-12-18 so options 3/4 (and 1) can be picked up cold.

### Option 1 — real GNU Bash 5 on WASIX (blocked)

- Exists: `icedcoffee/bash` — **GNU bash 5.2.37 for WASIX** (Debian
  build, "with working command substitution") on wasmer.io; Wasmer
  runs bash compiled to Wasm/WASIX (and Wasmer.sh pipes it to
  xterm.js). WASIX is Wasmer's WASI extension adding fork/processes —
  "bash makes extensive use of fork".
- Blocker: WASIX fork/processes are implemented by the **Wasmer
  runtime only**; no path found to embed Wasmer/WASIX on iOS
  (JIT-restricted platform; no iOS support in the search results
  reviewed). Would need an iOS-capable WASIX runtime = research project.
- Reopen if: Wasmer (or another WASIX runtime) ships an iOS
  interpreter build that Blink could link.

### Option 3 — GNU Bash 5 native port + custom fork/pipe/exec shim

- Idea: compile GNU Bash 5 for iOS as an in-process library; replace
  its `fork`/`exec`/`wait` syscalls with a shim over ios_system's
  command runner (threads + real `pipe()`; ios_system already has
  popen-based pipe machinery at `ios_system.m:2364-2405, 1108`).
- Why deferred: bash's internals assume true fork semantics (arbitrary
  process-state cloning); a faithful shim is large and fragile — high
  effort, high risk, best-in-class compatibility if it works.
- Reopen if: bashkit compat gaps block real dotfiles/scripts, or a
  spike proves iOS permits enough of fork/process management in-app
  for a port.

### Option 4 — emulated Linux userland (iSH-style)

- Idea: embed a CPU emulator (iSH's x86 usermode emulation model) +
  minimal Alpine-ish rootfs → stock GNU Bash 5 and all userland tools
  ("real Linux-ish" scripts).
- Why deferred: heaviest — CPU emulator + rootfs size, battery, memory;
  far beyond "just want the bash" (Jacob's own scoping) but the most
  compatible end state.
- Reopen if: script compatibility becomes the dominant need and
  battery/size cost is acceptable.

### Also surveyed (rejected for v1)

- `bash-web` + Waffle kernel (`waffle-computer/bash-web`, MIT, Rust
  shell engine on a TS/WASM POSIX kernel: tasks/pipes/fs; 78.2% of
  Oils GNU-bash 5.3.15 corpus; pre-1.0, 0★, browser-oriented) — good
  architecture reference for "forkless bash with pipelines"; no iOS
  host path.
- `bashkit` (chosen): MIT, 462★, 231 builtin command names, Rust,
  wasm/py/node/C ABI bindings; `bashkit.sh` docs.
- Blink's own ios_system pipes — partial popen pipelines in the legacy
  `blink>` shell; not bash semantics; untouched.

## Builder-check resolutions (2026-12-18)

Six gaps raised by the builder check; all ruled here (binding, Jacob may
veto any):

1. **Name collisions / bashkit feature set (D5):** disable bashkit's
   own optional runtimes (`ssh`, `python`/`cpython`, `typescript`,
   `sqlite`, `git` cargo features stay OFF). Blink's real commands
   **deliberately shadow** bashkit's virtual versions for non-core
   commands — `host_commands` = Blink's registered command names minus
   bashkit's core text/file utils (`ls`, `cat`, `grep`, `sed`, `awk`,
   `find`, …; exact set computed from bashkit's builtin list at
   runtime), minus the interactive-exclusion list. So from inside bash:
   `curl` is Blink's real curl, `geo` works — scripts really talk to the
   ios_system host. Only the two live dictionaries participate
   (`commandDictionary.plist`, `blinkCommandsDictionary.plist`);
   `extraCommandsDictionary.plist` is not loaded (`sideLoading=false`), so
   `python3`/`lua` are not bridged. Core utils remain bashkit builtins over
   the mounted FS. Interactive exclusions: `ssh`, `mosh`, `vim`, `telnet`,
   `rlogin`, `scp`, `sftp`.
2. **Toggle-ON change boundary (D2):** only the fresh-prompt path
   switches to Bash. `MCPSession`'s non-prompt flows — mosh restore
   from encoded state, `initialCommand` + success-URL automation
   (`blinkshell://run`), Catalyst auto-ssh — keep today's code paths
   unchanged under the toggle. Automations must not be routed through
   the buffered bridge (which rejects interactive commands).
3. **PS1 (D2):** v1 obtains `PS1` with a one-shot shim query after the
   rc script loads, then expands a simple subset in the shim/controller
   (`\w`, `\W`, `\u`, `\h`, `\$`, `\n`, `\\`, literal colors/escapes
   pass through). Dynamic `$(...)`/`\$(...)` prompts are a documented
   v1 limit. Default prompt `\w$ `.
4. **`bash` resolution (D3/D5):** from `blink>` the `bash` MAIN command
   starts an interactive bash session in the current session (`exit`
   returns to `blink>`); inside bash, `bash -c`/`bash script.sh`
   resolve to bashkit's own virtual re-invocation builtin (works; not
   the bridge). `bash` is excluded from `host_commands`; interactive
   nested bash-in-bash is not supported in v1 (documented).
5. **REPL input contract (D2):** v1 has no multi-line continuation —
   constructs spanning lines live in `.bashrc`, sourced files, or
   scripts (`bash script.sh`, `bash -c`); a syntax error prints bashkit's
   diagnostic. Commands reading terminal stdin interactively (`read`,
   bare `cat`) see EOF in v1 — documented limitation (`read` from a
   here-string/pipe works). Document both in the limitations note.
6. **Cancel acceptance (D2/G5):** Ctrl-C must return the prompt in
   ~≤1s for normal commands (`sleep`, `yes | head`). The shim enforces
   this with a wall-clock execution timeout around the async execute
   plus bashkit's cooperative `cancel`; if cooperative cancel proves
   insufficient for a builtin (measured in the Linux `cargo test`
   suite, which can run now), the shim's fallback is aborting the
   execute task and recreating the shell from snapshot/final env with
   cwd/env preserved. Builder measures and pins the behavior in tests;
   the manual matrix's `sleep 100` row stays as the device check.

## Open items for Jacob (before build)

1. **Confirm the v1 boundary D4/D5:** no bash readline (Blink's line
   editing in v1; bashkit Terminal in a later phase) and no interactive
   `ssh`/`mosh`/vim/telnet/rlogin/scp/sftp inside bash (buffered bridge only) — OK?
2. **`bash` command availability:** `bash` command always registered
   (nested/one-off scripts) even when the default-shell toggle is OFF —
   my call: yes; say if you'd rather gate it on the toggle.
3. Everything else marked [builder call] in the doc — builder's
   discretion, listed for visibility.
