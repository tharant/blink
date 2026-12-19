# Bash Shell in Blink — device verification notes (cloud Mac)

Fill failures verbatim here during the rented-Mac session; fixes land as
small commits on `feat/bash-shell`. Spec: `2026-12-18-blink-bash-shell-design.md`.

## Setup (upstream README Build + spec §Build/runbook notes)

- [ ] `git clone --recursive <fork> && cd blink && git checkout feat/bash-shell`
- [ ] `./get_frameworks.sh && ./get_resources.sh`
- [ ] `rm -rf Blink.xcodeproj/project.xcworkspace/xcshareddata/`
- [ ] `cp template_setup.xcconfig developer_setup.xcconfig` (set Apple dev id)
- [ ] Rust: `rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios`
- [ ] `cargo test --manifest-path BashShell/blink-bashkit/Cargo.toml` — shim
      tests must be green on the Mac too
- [ ] `./scripts/build-bashkit.sh` — produces
      `BashShell/build/blink-bashkit.xcframework` (device arm64 + simulator
      arm64/x86_64); the Xcode project links that path
- [ ] Simulator: `xcodebuild -project Blink.xcodeproj -scheme BlinkTests
      -sdk iphonesimulator -destination 'platform=iOS Simulator,name=iPad Air
      (5th generation)' test` — must be green locally too
- [ ] Device build & run (interactive shell, host bridge and Ctrl-C need a
      device; simulator covers only the compile gate)

## Manual matrix (spec §Testing 3)

Prereq: enable Settings → Configuration → **Local Shell: Bash** where a row
says "toggle ON". Rows not marked "toggle ON" can be run from `blink>` with
the `bash` command.

### Toggle ON / swap mode

- [ ] toggle ON → open a new local tab → tab starts in bash (not `blink>`)
- [ ] default prompt shows `\w$ ` (cwd-expanded); custom `PS1` in
      `~/.bashrc` is picked up after reload/new tab
- [ ] `ls`, `echo $((1+2))` work
- [ ] `false | true; echo $?` prints `0`; `echo $(echo hi)` prints `hi`
- [ ] pipelines stream as produced (slow producer: `for i in 1 2 3; do echo
      $i; sleep 1; done | cat` shows one line per second, not all at end)
- [ ] arrays and functions: `a=(x y); echo ${a[1]}`; `hi() { echo "hi $1";
      }; hi bob`
- [ ] `~/.bashrc` `alias ll='ls -la'` + `ll` works after reload/new tab
      (aliases from rc are active in the interactive shell)
- [ ] `bash -c 'echo hi | tr a-z A-Z'` prints `HI`
- [ ] `bash script.sh arg1 arg2` runs a script file from Blink's filesystem;
      positional params and `BLINK_BASH_ARGS` reflect the args
- [ ] `bash ~/script.sh` expands `~/` against Blink's filesystem home
      (`[BlinkPaths homePath]`), not the app sandbox home
- [ ] host bridge from inside bash: `curl --version`, `geo current` — real
      Blink commands run, output/exit code returned to the script
- [ ] multi-tab host command routing: open two local bash tabs; run a host
      command (e.g. `curl --version` / `geo current`) in tab A then tab B.
      Each shell's host callback runs against its own bridge (no cross-tab
      output, missing bridge, or wrong session); repeat with tabs swapped
- [ ] `ssh host` from inside bash → rejected with "interactive command not
      supported inside bash; run it from blink> or a host tab" (exit 126);
      no hang, no callback into the buffered bridge
- [ ] reject rows (`vim`, `telnet`, and similarly `scp`/`sftp`/`rlogin`):
      `vim file`, `telnet host` from inside bash → same 126 rejection
      message, no hang; do not test them as working in bash
- [ ] Ctrl-C during `sleep 100` → command aborts and prompt returns in ~≤1s;
      next command still works
- [ ] `exit` in swap mode closes the session (like `exit` in `blink>`);
      `^D` at prompt does the same
- [ ] Ctrl-C at an idle prompt does not kill the shell/tab

### `bash` command mode / from `blink>`

- [ ] `bash` alone from `blink>` starts a nested interactive bash; `exit`
      returns to `blink>` (MCP prompt resumes, session stays open)
- [ ] `bash` inside bash (interactive bash-in-bash) is not supported in v1;
      `bash -c` and `bash script.sh` inside bash run via bashkit's own
      virtual re-invocation builtin (works)
- [ ] `bash -c 'echo hi'` from `blink>` streams output and exits with the
      script's code; `bash --version` prints the pinned bashkit version
- [ ] nested `bash` startup failure falls back/errors visibly, never bricks
      the session

### Toggle OFF / regression

- [ ] toggle OFF → new local tab shows `blink> ` and behaves byte-for-byte
      like before (existing commands, mosh restore, `initialCommand` /
      `blinkshell://run`, Catalyst auto-ssh untouched)
- [ ] `bash` command still registered and usable from `blink>` with toggle
      OFF (scripts/one-off; interactive nested too)
- [ ] long session memory/battery sanity: run a long interactive bash
      session (pipelines, host bridge calls, cwd changes) → memory stable,
      no runaway thread/CPU growth; host-bridge callbacks do not leak
      threads or temp files

## Known v1 limits (document in PR notes; observe if they bite on-device)

- bashkit is bash-*compatible*, not GNU Bash 5: scripts depending on exact
  GNU Bash 5 behavior may miss. Revisit spec options 3 (native Bash port +
  fork shim over ios_system) / 4 (emulated userland) if this blocks real
  use.
- No multi-line REPL continuation: constructs spanning lines live in
  `~/.bashrc`, sourced files, or scripts (`bash script.sh`, `bash -c`). A
  syntax error prints bashkit's diagnostic.
- No interactive stdin in v1: `read` and bare `cat` see EOF; `read` from a
  here-string/pipe works.
- Line editing/tab completion/history expansion/vi keys are Blink's line
  input, not bash readline. `history`/`fc` builtins exist inside bashkit.
- `PS1` is queried once after `~/.bashrc` loads and expanded as a simple
  subset (`\w \W \u \h \$ \n \\`, literals/colors pass through); dynamic
  `$(...)` prompts are not re-evaluated per prompt in v1.
- `~/.bashrc` is loaded for the interactive REPL only, not for `bash -c` /
  `bash script.sh` (matches non-interactive bash convention).
- Interactive commands (`ssh`, `mosh`, `vim`, `telnet`, `rlogin`, `scp`,
  `sftp`, anything needing the live terminal) are rejected inside bash with
  exit 126; use `blink>` or a host tab. Phase-2 idea: park bashkit, hand the
  terminal to the ios_system command, resume.
- Only the two live command dictionaries participate
  (`commandDictionary.plist`, `blinkCommandsDictionary.plist`);
  `extraCommandsDictionary.plist` is not loaded with `sideLoading=false`, so
  `python3`/`lua` are not bridged and were removed from the matrix/help
  claims. `curl`, `geo`, ... are bridged.
- `terminate` cannot cancel during `blink_bash_create`/`~/.bashrc` sourcing
  (documented v1 limit; create/rc is not restructured).
- Host callbacks are serialized per bridge (`_hostExecutionLock`); concurrent
  bash jobs (`host-a & host-b &`) run sequentially through the ios_system
  bracket, and cancel never waits on that lock.
- The per-bridge ios_system session record is retained for the bridge's
  lifetime: `ios_closeSession()` clears the calling thread's TLS
  `currentSession` unconditionally, so it is not safe to call from teardown.
- Nested interactive bash-in-bash is unsupported in v1 (each `bash` command
  starts its own handle; `bash -c`/script dispatch inside bash is bashkit's
  virtual builtin).
- Host bridge is buffered/captured IO (stdout/stderr captured, exit code
  mapped to script status), not streaming to the terminal while a host
  command runs.
- `create` failure in swap mode falls back to `blink>` with a visible error
  rather than bricking the session.

## Deferred minors from task reviews (not acceptance blockers)

Task 1 (shim crate):

- double-mount when cwd == home
- explicit tokio `macros` feature in Cargo.toml
- silent in-memory fallback if home/cwd absent at create
- `user_data` ABI note (resolved in final fix wave: out_ctx is passed as
  host_cb user_data)
- excluded-command test doesn't assert the 126 exit prefix explicitly
- test race / `assert_eq!` inside `extern "C"`
- ignored startup `shopt`/rc errors
- writable-mount stderr warning
- `free`/`cancel` race documentation notes

Task 2 (ObjC controller/bridge/command/settings):

- `\W` home compaction in prompt expansion
- PS1 query hygiene (`__blink_rc`, `printf` shadowing, `_executing` gap)
- apostrophe quoting verification
- create-failure double prompt
- stream-restore divergence
- temp-file permissions / `fdopen` leak
- `ensureHandle`/`cleanupHandle` theoretical concurrent-call clobber (no
  current call pattern)
- single-pid cancellation bookkeeping + narrow cancel/start window
  (resolved in final fix wave: serialized bridge, atomic fork/register,
  bounded terminate retry)
- transient POLLHUP `_EOT` micro-window
- `prepareHostSession` cross-tab context mutation
- nested `bash` runs on `_cmdQueue`
- host session record retained (documented not safe to close in teardown)
- `__blink_bash_prompt_status` shell var exposure
