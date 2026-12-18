# blink-bashkit

Rust shim crate wrapping the pinned [`bashkit`](https://github.com/everruns/bashkit)
0.24.0 interpreter behind the small C ABI declared in
`BashShell/include/blink_bashkit.h`. Blink's `BashSessionController` drives it;
custom builtins in the `host_commands` config delegate Blink/ios_system
commands through `host_cb`; Blink's home and tmp directories are mounted
read-write at the same absolute VFS paths and allowlisted.

## Build and test

```sh
# Linux lane (unit/integration tests):
cargo test --manifest-path BashShell/blink-bashkit/Cargo.toml

# macOS/iOS lane (static xcframework):
./scripts/build-bashkit.sh
```

## C ABI notes

- `blink_bash_create(config_json, host_cb, out_cb, out_ctx, out_err)`:
  `out_ctx` is overloaded — the same pointer value is passed to both `out_cb`
  as `ctx` and `host_cb` as `user_data` (NULL is passed through to both).
- Config JSON includes `"tmp": "<abs or empty>"`; a non-empty existing tmp
  directory is mounted read-write at its absolute VFS path and allowlisted
  (skipped if already covered by the home/cwd mount).
- `blink_bash_last_exit_requested(h)` is an additive accessor: returns 1 when
  the last completed `blink_bash_execute` took the shell `exit` control flow
  (`exit`, `exit N`, compound `if ...; then exit; fi`), 0 for non-executed
  `exit` words (`true || exit`) and subshell/pipeline exits.
- No Rust panic unwinds across FFI; `host_cb` output buffers are malloc'd and
  freed with libc `free` by the shim.

## THIRD_PARTY_NOTICES

This crate depends on `bashkit` 0.24.0 (https://github.com/everruns/bashkit),
licensed under the MIT License.

```
MIT License

Copyright (c) Everruns and bashkit contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
