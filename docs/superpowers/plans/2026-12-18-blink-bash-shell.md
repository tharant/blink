# Blink Bash Shell Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An in-process bash-compatible local shell for Blink (bashkit via a thin Rust shim + C ABI), with `~/.bashrc` customization, scripts, pipelines/`$()`, an ios_system host-command bridge, a Settings toggle swapping `blink>` for bash, and a `bash` command.

**Architecture:** Rust shim crate `BashShell/blink-bashkit` wraps the pinned `bashkit` crate behind a small C ABI (create/execute+streaming/cancel/free, host-command callback), statically linked into the Blink app. An ObjC `BashSessionController` drives it over `TermDevice` streams; `BashHostBridge` implements the host callback by running ios_system commands through the proven `ios_fork`/`ios_setStreams`/`ios_system`/`ios_waitpid` bracket; a Settings toggle routes fresh local-session prompts to bash; a `bash` command gives scripts/one-off runs from `blink>`.

**Tech Stack:** Rust (bashkit 0.24.0, MIT), C ABI, Objective-C, SwiftUI (Settings toggle), Xcode/iOS.

**Spec:** `docs/superpowers/specs/2026-12-18-blink-bash-shell-design.md` (the spec travels with this plan; executors read both, including "Builder-check resolutions").

## Global Constraints

- Branch `feat/bash-shell` (off `raw`); worktree `/home/jlambert/development/blink`. Feature commits never mix with docs commits or fork-only CI commits (`.github/workflows/*` changes are fork-only, stripped before any upstream PR).
- **Pin `bashkit = "=0.24.0"`**; disable its optional runtimes (`ssh`, `python`/`cpython`, `typescript`, `sqlite`, `git` features stay OFF; enable only what the crate needs for core bash + `realfs` mount support). Record license (MIT) + lockfile.
- Shim crate lives at `BashShell/blink-bashkit/` and is **testable on Linux with `cargo test`** (rustup/cargo present locally). iOS compile is gated by fork CI; device validation deferred to the Mac `mac-notes`.
- **C ABI is the contract** (`BashShell/include/blink_bashkit.h`): `blink_bash_create`, `blink_bash_execute`, `blink_bash_cancel`, `blink_bash_free`, `blink_bash_version`. No Rust panic may unwind across FFI. Callback-allocated buffers are freed by the shim with libc `free`.
- ObjC files carry the repo's standard GPL header (copy the header block from a neighboring file, e.g. `Blink/GeoManager.m`); follow surrounding style; no drive-by refactors.
- Settings key: `extern NSString *const BKUserConfigLocalShellBash = @"localShellBash";` (default OFF via missing-key read). Only the fresh-prompt path switches under the toggle; mosh restore, `initialCommand`, Catalyst auto-ssh paths stay untouched.
- Host bridge: `host_commands` = Blink-registered command names from the two live dictionaries (`commandDictionary.plist`, `blinkCommandsDictionary.plist`; `extraCommandsDictionary.plist` is not loaded with `sideLoading=false`) minus bashkit core-utils set minus interactive-exclusion `{ssh, mosh, vim, telnet, rlogin, scp, sftp}`; Blink's real commands shadow bashkit's virtual ones; `bash` is excluded from `host_commands` (bashkit owns it) but is **not** in the interactive rejection list.
- No multi-line REPL continuation, no interactive stdin (`read`) in v1; PS1 via one-shot query + simple backslash expansion; Ctrl-C returns prompt in ~≤1s (wall-clock timeout + cooperative cancel, fallback task-abort in shim). All documented limits go into the mac-notes + PR notes.
- Commit style: plain imperative subject, no type prefixes; `git commit -v`; never skip hooks.

## Review Focus

Five failure modes most likely to bite a real user; each pinned to a test in Task 1:

1. **Pipelines/`$()` don't behave like bash or don't stream** → `pipeline_and_substitution_semantics`, `streaming_callback_receives_output` (Task 1).
2. **Host command name collision resolves to bashkit's virtual version instead of Blink's real command** → `host_builtin_shadows_bashkit_builtin` (Task 1) + bridge wiring in Task 2.
3. **Interactive commands (`ssh`/`mosh`/`vim`/`telnet`/`rlogin`/`scp`/`sftp`) enter the buffered bridge and hang the session** → `excluded_interactive_never_hits_host_cb` (Task 1) + exclusion list in Task 2.
4. **Ctrl-C cannot break a long single command (`sleep 100`)** → `cancel_returns_within_one_second` (Task 1) — the shim's timeout/task-abort fallback must make this pass.
5. **Malformed config / invalid UTF-8 / runaway script panics across FFI or hangs** → `invalid_config_and_bad_input_are_errors`, `limits_stop_runaway_loop` (Task 1).

---

### Task 1: Rust shim crate `blink-bashkit` + C header (Linux-testable; can run in parallel with Task 2)

**Files:**
- Create: `BashShell/include/blink_bashkit.h`
- Create: `BashShell/blink-bashkit/Cargo.toml` (package `blink-bashkit` v0.1.0; `[lib] crate-type = ["staticlib", "rlib"]`; `bashkit = "=0.24.0"` with minimal features; a small tokio current-thread runtime dep for sync C ABI wrappers; `rust-toolchain.toml` pins stable)
- Create: `BashShell/blink-bashkit/src/lib.rs` (+ `config.rs`, `host.rs`, `ffi.rs` as natural)
- Create: `BashShell/blink-bashkit/tests/shim_tests.rs`
- Modify: `.gitignore` (add `BashShell/blink-bashkit/target/`, `BashShell/build/`)

**Interfaces:**
- Consumes: bashkit 0.24.0 public Rust API (`Bash` builder, `BuiltinRegistry` custom builtins, `InMemoryFs`/mount, streaming/`execute`, cancellation, limits, env/cwd config) — **the implementer inspects the pinned crate source in `~/.cargo/registry/` after `cargo add` and adapts the shim; the C contract below does not move.**
- Produces (Task 2 consumes verbatim):

```c
// BashShell/include/blink_bashkit.h
typedef struct blink_bash blink_bash;
typedef int (*blink_bash_host_cb)(
    void *user_data,
    const char *name,
    const char *const *argv, int argc,
    const char *stdin_bytes, size_t stdin_len,
    const char *cwd,
    char **out_stdout, size_t *out_stdout_len,
    char **out_stderr, size_t *out_stderr_len,
    int *out_exit_code);
typedef void (*blink_bash_out_cb)(void *ctx, int stream, const char *bytes, size_t len);
blink_bash *blink_bash_create(const char *config_json,
    blink_bash_host_cb host_cb, blink_bash_out_cb out_cb, void *out_ctx,
    char **out_err);
int blink_bash_execute(blink_bash *h, const char *script, size_t script_len,
    int *out_exit_code, char **out_err);
void blink_bash_cancel(blink_bash *h);
void blink_bash_free(blink_bash *h);
const char *blink_bash_version(void);
// returns: 0 success, nonzero error (out_err malloc'd, freed via blink_bash_free_string)
void blink_bash_free_string(char *s);
```

Config JSON (created by Task 2, consumed by the shim): `{"cwd":"<abs>","home":"<abs>","tmp":"<abs or empty>","env":{...},"rc_path":"<abs or empty>","host_commands":["cur","..."],"excluded_interactive":["rlogin","scp","sftp","mosh","ssh","telnet","vim"],"limits":{"max_commands":N,"exec_timeout_ms":N}}`. Semantics: `rc_path` non-empty → sourced at create/start before first execute; `tmp` optional (empty/absent = not mounted) → non-empty existing directory mounted read-write at its absolute VFS path and added to `allowed_mount_paths` (skipped when already covered by the home/cwd mount); `host_commands` → registered as bashkit custom builtins delegating to `host_cb` (a builtin name that collides with a bashkit baked-in replaces it per bashkit's custom-builtin precedence); any name in `excluded_interactive` → its builtin returns stderr message `"<name>: interactive command not supported inside bash; run it from blink> or a host tab"` + exit 126 WITHOUT calling `host_cb`; `stream: 1=stdout, 2=stderr`; callback return values of `host_cb`: 0 = handled (`*out_exit_code` set), nonzero = shim turns it into a normal command failure; `blink_bash_execute` streams live through `out_cb` and returns the exit code; cancel/wall clock: `exec_timeout_ms` (default 15000 for plain runs; controller passes larger for interactive sessions if wanted) bounds any single execute, and `blink_bash_cancel` aborts promptly at command/await boundaries (fallback: abort the async task + rebuild shell preserving cwd/env — implement whichever makes the test pass). `out_ctx` passed to `blink_bash_create` is overloaded: the same pointer value is passed to `out_cb` as `ctx` and to `host_cb` as `user_data` (NULL passes through to both); `blink_bash_last_exit_requested(handle)` is an additive accessor reporting whether the last completed execute took the shell `exit` control flow.

- [ ] **Step 1: Read the pinned crate.** `cd BashShell/blink-bashkit && cargo init --lib --name blink-bashkit` then add `bashkit = "=0.24.0"` (minimal features) and read the crate's docs/source for: builder options (env/cwd/mounts/allowed paths/limits), custom-builtin trait+registry, streaming execution API, cancel API, error types. Record findings in the report (this settles the spec's "builder verifies API" items).
- [ ] **Step 2: Write the C header** exactly as pinned above.
- [ ] **Step 3: Write the failing tests** (`tests/shim_tests.rs`; a tiny Rust test harness calls the shim's Rust-side API — the same path the C ABI wraps). Tests with pinned assertions:
  - `pipeline_and_substitution_semantics` — `printf 'b\na\n' | sort` → stdout `"a\nb\n"`, exit 0; `echo "v=$(echo hi)"; x=1; echo $((x+2))` → `"v=hi\n3\n"`; `false | true; echo $?` → `"0\n"`; `(cd /tmp && pwd); pwd` differs only via mounted dirs where set.
  - `functions_aliases_rc_are_loaded` — rc file defines `alias ll='echo LL'` and `hi() { echo "hi $1"; }`; after start, execute `shopt -s expand_aliases 2>/dev/null; ll; hi bob` → `"LL\nhi bob\n"`.
  - `streaming_callback_receives_output` — `for i in 1 2 3; do echo $i; done` → `out_cb` invoked ≥1 time with stream 1 and total bytes `"1\n2\n3\n"`.
  - `host_builtin_roundtrip_and_stdin` — `host_commands:["echo-host"]`; script `printf 'in' | echo-host a b; echo rc=$?`; fake callback asserts `argv == ["echo-host","a","b"]`, `stdin == "in"`, returns stdout `"ok\n"`, stderr `"e"`, exit 7 → combined assertions: out contains `ok`, `rc=7`; callback called once.
  - `host_builtin_shadows_bashkit_builtin` — `host_commands:["curl"]`, fake callback returns `"blink-curl\n"`: `curl http://x` → `"blink-curl\n"` (host cb called; bashkit's virtual curl NOT used). (If curl isn't a baked-in without features, pick an available baked-in name such as `seq`/`cat` and assert shadowing — document which.)
  - `excluded_interactive_never_hits_host_cb` — `excluded_interactive:["ssh"]` + `host_commands:["ssh"]`; `ssh host` → nonzero exit, stderr contains `interactive command not supported`, callback NOT invoked.
  - `cancel_returns_within_one_second` — spawn execute(`sleep 100`) on a thread; after 200 ms call cancel; assert execute returns within 1 s (wall clock), with cancelled result/exit; second execute `echo ok` → `"ok\n"` (shell usable after cancel). This test decides the timeout/task-abort fallback.
  - `exec_timeout_bounds_runaway` — `limits.exec_timeout_ms=300`; execute(`sleep 100`) → returns ≤1.5s as timeout/cancel error, not a hang.
  - `limits_stop_runaway_loop` — `limits.max_commands=50`; `while true; do :; done` → returns with error/limit status.
  - `invalid_config_and_bad_input_are_errors` — `blink_bash_create("not json")` → null handle + non-empty error (no panic); execute with invalid UTF-8 → error result (no panic/crash).
  - `mount_realfs_roundtrip` — create temp dir, configure as mounted allowed path; script `echo hi > <mounted>/f; cat <mounted>/f` → `"hi\n"` and host-file exists (uses bashkit's real-fs mount feature; if mount needs a cargo feature enable only that one).
- [ ] **Step 4: Run `cargo test`** → tests fail (stubs/unimplemented). Expected: compile-ok, assertions fail.
- [ ] **Step 5: Implement the shim** (`config.rs` JSON parse/build bashkit instance, `host.rs` builtin trampoline + exclusion handling, `ffi.rs` C ABI with `catch_unwind` + libc-free wrappers, `lib.rs` sync runtime + execute/timeout/cancel logic) until every test is green.
- [ ] **Step 6: Run `cargo test`** → all tests PASS, run twice for determinism; also `cargo build --release` succeeds.
- [ ] **Step 7: Commit** (`git add .gitignore BashShell/include BashShell/blink-bashkit`; `git commit -v -m "Add bashkit shim crate and C ABI for the Blink bash shell"`).

### Task 2: ObjC shell controller + host bridge + `bash` command + Settings toggle + MCPSession routing (parallel with Task 1; consumes its header)

**Files:**
- Create: `BashShell/BashSessionController.h/.m` (ObjC; lifecycle, prompt/readline loop, streaming output → device stream, cancel on ^C, PS1 query+expansion, rc path default `$HOME/.bashrc`)
- Create: `BashShell/BashHostBridge.h/.m` (ObjC; `blink_bash_host_cb` implementation: shell-quote argv, write stdin to temp file, run via `ios_fork`/`ios_setStreams`/`ios_settty`/`ios_system`/`ios_waitpid` bracket with stdout+stderr captured to temp files, return buffers; builds the config JSON incl. `host_commands` computed from the two live `Blink/Resources` command dictionaries (`commandDictionary.plist`, `blinkCommandsDictionary.plist`) minus bashkit core-utils set minus interactive exclusions `{ssh, mosh, vim, telnet, rlogin, scp, sftp}`; `bash` is removed from `host_commands` but not from `excluded_interactive`)
- Create: `BashShell/BashCommand.m` (`blink_bash_main(int argc, char *argv[])`: `-c`, script file, interactive nested, `--version`; registered MAIN)
- Modify: `Resources/blinkCommandsDictionary.plist` (add `bash` → `MAIN`, `blink_bash_main`, `""`, `"no"` — mirror the `geo` entry at :124-130)
- Modify: `Settings/ViewControllers/UserConfiguration/BKUserConfigurationManager.h/.m` (add `BKUserConfigLocalShellBash = @"localShellBash"` beside existing keys)
- Modify: `Settings/SettingsView.swift` `Section("Configuration")` (~:154-191): inline Toggle "Local Shell: Bash" + caption, pattern of the geo toggle
- Modify: `Sessions/MCPSession.m` (`executeWithArgs:` fresh-prompt path ~:120-135: if `BKUserConfigLocalShellBash` ON → hand the session to `BashSessionController` instead of `[_device prompt:@"blink> "…]`; on bash exit → `[self.delegate sessionFinished]`. Touch ONLY the non-Catalyst fresh-prompt branch; mosh-restore, `initialCommand`, Catalyst branches untouched.)
- Modify: `Blink.xcodeproj/project.pbxproj` (add the 5 new files to Blink target sources; link `blink-bashkit` static lib/xcframework path `BashShell/build/…`; header search path `BashShell/include`)

**Interfaces:**
- Consumes: Task 1 C header verbatim (include via `#import "blink_bashkit.h"`).
- Produces (Task 3 consumes): `Blink/Commands` registration name `bash`; class `BashSessionController` with `- (instancetype)initWithDevice:(TermDevice *)device;` and `- (void)runInteractive;` (returns when shell exits); `BashHostBridge` internal.

- [ ] **Step 1: Read the anchors.** Confirm in the tree: `MCPSession` readline listener protocol/method (how MCPSession receives a line from `TermDevice` — `MCPSession.m` init/readlineListener and `TermDevice.h`), `[BlinkPaths homePath]` (already used at `Sessions/MCPSession.m:89-91`), `_device.stream`/`openTTY` usage in `MCPSession._runCommand:` (~:204-234), `geo` plist entry (Resources/blinkCommandsDictionary.plist:124-130), the geo toggle row in `SettingsView.swift` (~:184-198), `BKUserConfigurationManager` key block, pbxproj sections for `Blink` target sources/frameworks/build settings (grep `GeoManager.m` references as a template for adding file refs).
- [ ] **Step 2: Implement `BashHostBridge`** — config-JSON builder (env seeded from session env: HOME=[BlinkPaths homePath], PATH, LANG/LC_*, TERM, TZ, `BLINK_BASH=1`; `host_commands` = command names from `Resources/commandDictionary.plist` + `Resources/blinkCommandsDictionary.plist` minus a hardcoded core-utils denylist (ls, cat, echo, printf, grep, sed, awk, find, sort, tr, wc, head, tail, cp, mv, rm, mkdir, touch, cut, uniq, tee, xargs, seq, basename, dirname, readlink, realpath, chmod, stat, date, sleep, true, false, test, env, export, pwd, cd: builder copies bashkit's builtin names found in Step Task 1 report) minus interactive exclusions `{ssh, mosh, vim, telnet, rlogin, scp, sftp}` and minus `bash` from `host_commands` only (not from `excluded_interactive`)) + host callback (quote each argv token single-quote-safe, stdin via temp file, run bracket with stdout/stderr temp files, read bytes into malloc'd buffers, exit code from `ios_waitpid`/`global_errno` as neighboring code does).
- [ ] **Step 3: Implement `BashSessionController`** — create handle (config via bridge; `out_cb` appends bytes to the terminal via the device stream write path used by `_runCommand`/stdout streams; thread-safety per Bashkit contract: one execute at a time), interactive loop: write prompt (`PS1` queried from shell after rc: execute `printf '%s' "$PS1"` capturing, expand `\w \W \u \h \$ \n \\`, default `\w$ `), read line via device readline (same listener pattern as MCPSession), execute via `blink_bash_execute`, print `out_err` as stderr-style text, loop until `exit`/EOF → return. Ctrl-C: intercept interrupt/cancel hook used by device raw mode (match what MCPSession does for killing commands) → `blink_bash_cancel`. No multi-line continuation (v1; syntax errors shown from `out_err`).
- [ ] **Step 4: Implement `BashCommand.m`** — `blink_bash_main`: parse `-c` (run one script via controller-execute, stream, exit with its code), `--version` (print `blink_bash_version()` + "bashkit"), a path arg (read file from Blink fs — `[NSData dataWithContentsOfFile:]`; run; args exported as `$0..$n`? v1: `bash script.sh [args…]` — pass args through env `BLINK_BASH_ARGS` or shim support; pin: script sees args if shim/bashkit supports positional params via `-- args`, else documented), no args → `BashSessionController runInteractive` nested (returns to `blink>` prompt on exit).
- [ ] **Step 5: Settings + routing** — add key + inline toggle; route `MCPSession.executeWithArgs:` fresh-prompt branch when ON (`#if !TARGET_OS_MACCATALYST` path) to controller; keep all other branches verbatim.
- [ ] **Step 6: plist + pbxproj** — add `bash` entry; add file refs/build files for the 5 new files to the Blink target; link the static lib produced by Task 3's script (path `BashShell/build/blink-bashkit.xcframework` or `.a`; builder picks and documents both in pbxproj + build script).
- [ ] **Step 7: Static self-check** — grep every new symbol (`blink_bash_*`, `BKUserConfigLocalShellBash`, `blink_bash_main`, `BashSessionController`) for consistent spelling across files; verify ObjC↔C signatures match header; confirm no edits outside the listed files; verify pbxproj parses (`plutil -lint Blink.xcodeproj/project.pbxproj` if plutil available on Linux — else careful review against neighboring entries).
- [ ] **Step 8: Commit** (`git commit -v -m "Add bash session controller, host bridge, bash command and shell toggle"`).

### Task 3: Build script + CI wiring + verification + device notes (after Tasks 1-2)

**Files:**
- Create: `scripts/build-bashkit.sh` (checks rustup targets `aarch64-apple-ios`, `aarch64-apple-ios-sim`; `cargo build --release --manifest-path BashShell/blink-bashkit/Cargo.toml`; assembles `BashShell/build/blink-bashkit.xcframework` (static, device+sim) or `.a` — same artifact Task 2's pbxproj references)
- Modify (fork-only commit): `.github/workflows/build.yml` — add steps before `BlinkTests`: rustup install + `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`, `./scripts/build-bashkit.sh`; plus a fast `cargo test --manifest-path BashShell/blink-bashkit/Cargo.toml` step (rustup on the runner; same job)
- Create: `docs/superpowers/specs/bash-shell-mac-notes.md` (device matrix from the spec §Testing 3, docs commit)
- Modify: `BashShell/blink-bashkit/…` only if CI surfaces compile errors (fix in owning Task 1 file) or Task 2 files for Swift/ObjC compile drift (fix in place, same commit discipline)

**Interfaces:**
- Consumes: Task 1 crate/header, Task 2 pbxproj/file list.
- Produces: green fork CI + Mac runbook.

- [ ] **Step 1: Write `scripts/build-bashkit.sh`** (executable; `set -euo pipefail`; errors clearly if not on macOS). Run it on the cloud Mac only (Linux has no Apple SDK); locally verify `bash -n scripts/build-bashkit.sh`.
- [ ] **Step 2: Update fork CI workflow** (rustup + targets + cargo test + build script before `BlinkTests`; cache `~/.cargo` + `BashShell/blink-bashkit/target`). This is a fork-only commit (subject suffix `[fork-only]`).
- [ ] **Step 3: Push branch and watch CI** (`git push fork feat/bash-shell`; `gh run watch <id> -R tharant/blink --exit-status`). Fix compile failures in owning files until `BlinkTests` + cargo tests are green. (Task 2's pbxproj edits are the expected source of first-round drift; fix them carefully against neighboring entries.)
- [ ] **Step 4: Write `docs/superpowers/specs/bash-shell-mac-notes.md`** — device matrix: toggle ON new tab bash; prompt; pipelines streaming; `$()`; arrays/functions; alias/function from `~/.bashrc`; `bash -c`; `bash script.sh`; host bridge (`curl --version`, `python3 -c`, `geo current`); `ssh` rejection message; Ctrl-C `sleep 100` ≤1s; `exit` swap vs `blink>`; nested `bash`; toggle OFF byte-for-byte old behavior; nested bash-in-bash unsupported note; `read` EOF note. Separate docs commit.
- [ ] **Step 5: Commit + push** (`scripts/build-bashkit.sh` with feature commit; workflow fork-only; notes docs commit).


## Amendments (final-review fix wave, 2026-12-18)

Applied after whole-branch review; kept as history notes rather than rewriting
the task steps above:

- **Host callback owner (`out_ctx` overload)**: `make_host_fn` now passes the
  `out_ctx` value given to `blink_bash_create` as `host_cb`'s `user_data`
  (same pointer as `out_cb`'s `ctx`). ObjC `BashHostBridgeCallback` resolves
  `user_data` as `BashSessionController` first (→ its `hostBridge`), keeping
  the `activeBridge`/registered fallback for NULL. This fixes multi-shell
  routing after host callbacks moved to shim `spawn_blocking` threads.
- **Config JSON `tmp`**: added optional `"tmp":"<abs or empty>"`; mounted
  read-write at the same absolute VFS path + allowlisted (duplicate-guarded
  when under home/cwd). Controller passes resolved/standardized
  `NSTemporaryDirectory()` (created if missing). Test:
  `tmp_dir_is_mounted_roundtrip`.
- **Interactive exclusion list**: single shared helper in `BashHostBridge.m`:
  `ssh, mosh, vim, telnet, rlogin, scp, sftp` used for `host_commands`
  removal, `excluded_interactive` config, and the bridge-side rejection guard.
  `bash` is removed from `host_commands` only.
- **Live dictionaries only**: only `commandDictionary.plist` and
  `blinkCommandsDictionary.plist` participate (`extraCommandsDictionary.plist`
  is not loaded because `sideLoading=false`); `python3`/`lua` are not bridged
  and were removed from help/matrix claims.
- **Exit detection**: replaced the regex `isExitCommand:` heuristic with an
  additive C accessor `blink_bash_last_exit_requested()` backed by bashkit's
  `on_exit` hook; `true || exit`/`false && exit` stay open, compound
  `if ...; then exit; fi` exits, subshell/pipeline exits do not.
- **Cancel/fork safety**: the cancellation check + `ios_fork()` + active-pid
  registration is atomic under `_callbackCondition`; once forked the bridge
  always enters `ios_system` (so `ios_storeThreadId()` unlocks `pid_mtx`);
  `terminateIosPid:` retries bounded while the command thread id is `-1`.
- **Concurrent host callbacks**: serialized per bridge with
  `_hostExecutionLock`; `cancelActiveCommand` never takes that lock.
  `_activeHostPid` is only cleared by the callback that owns it.
- **Autorelease pools**: `BashHostBridgeCallback`, interactive prompt/line
  cycles in `runInteractive`, and `blink_bash_main` now drain pools.
- **Hygiene**: leading `~/` expanded via `[BlinkPaths homePath]` in
  `runScriptFile:`; cached `UTF8String`; removed duplicate exit-code fixup;
  `--version` prints version + one-line capabilities; `cargo build --locked`
  in `scripts/build-bashkit.sh`; added
  `BashShell/blink-bashkit/README.md` with MIT attribution.
- **Documented v1 limits**: `terminate` cannot cancel during
  `blink_bash_create`/rc sourcing; the per-bridge ios_system session record
  is retained because `ios_closeSession()` clears the caller's TLS session.
