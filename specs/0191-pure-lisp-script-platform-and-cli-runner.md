# 0191: Pure-Lisp CLI Script Platform, Standard Libraries, Unified Runner, and JS-Interop Lint Guard

- Status: stable
- Implementation: implemented

## Summary

Completes an idiomatic, pure-Lisp engineering and automation scripting surface across four coordinated layers without introducing handwritten host JavaScript into user scripts or breaking existing compatibility contracts:

1. **Native CLI Platform Packages (`platform/{path,fs,process,exec,crypto,cli,zlib,http,net}.eli`)**:
   - Exported as `eliscript/platform/path`, `eliscript/platform/fs`, `eliscript/platform/process`, `eliscript/platform/exec`, `eliscript/platform/crypto`, `eliscript/platform/cli`, `eliscript/platform/zlib`, `eliscript/platform/http`, and `eliscript/platform/net` (each with `.mjs` aliases).
   - Encapsulate host `node:*` bindings inside the platform boundary and enforce a pure-Lisp data contract at all exported boundaries: inputs and options accept Lisp primitives, keywords, persistent Vectors/Lists, and persistent Maps (or keyword tail arguments for options); outputs return primitives, `Uint8Array` byte buffers, persistent Vectors, persistent Maps, or canonical `eliscript/result` values.
   - `platform/fs`: bounded reads (`:max-bytes`, `:fatal-utf8`, `:ignore-bom`), `:mode` support on writes, atomic byte/text writes (`write-bytes-atomic`, `write-text-atomic`), `fsync`, recursive filtered directory copy (`copy-dir`), `chmod`, `symlink`, `readlink`, `hardlink`, `access?`, `executable?`, `rmdir`, `read-dir`, and `stat`/`lstat` (`:mode`, `:ino`, `:dev`).
   - `platform/path`: `path-join`, `path-resolve`, `path-dirname`, `path-basename`, `path-extname`, `path-relative`, `path-normalize`, `path-absolute?`, `path-file-url->path`, `path->file-url`, `path-sep`, and `path-delimiter`.
   - `platform/process`: `argv`, `raw-argv`, `cwd`, `chdir`, `env`, `env-get`, `env-require`, `env-set`, `env-unset`, `kill`, `tmpdir`, `homedir`, `cpu-count`, `os-type`, `os-release`, `runtime-version`, `write-stdout`, `write-stderr`, `write-stdout-bytes`, `write-stderr-bytes`, `on-signal`, `entry-file`, `project-root`, `main-module?`, `hrtime-ns`, `executable-path`, `set-exit-code`, and `exit`.
   - `platform/exec`: synchronous/bounded process execution (`exec-sync`, `exec-async`, `exec-bounded` with `:stdio`, `:detached` process-group cleanup, `:kill-signal`, `Uint8Array` `:stdin`, `:elapsed-ns`, `:error-code`, `:stdout-bytes`, `:stderr-bytes`) plus interactive subprocess control (`spawn`, `child-pid`, `child-write`, `child-close-stdin`, `child-read-stdout`, `child-read-stderr`, `child-read-line`, `child-wait`, `child-kill`, `child-alive?`).
   - `platform/crypto`, `platform/cli`, `platform/zlib`: streaming digests/UUIDs/random bytes, declarative CLI argument parsing, and zlib compression (`deflate`, `inflate`, `gzip`, `gunzip`).
   - `platform/http` & `platform/net`: preserves standalone `globals` / `readHttpGlobal` with zero static `node:*` imports while adding pure-Lisp async `http-request`, loopback HTTP/WebSocket `http-serve`, WebSocket client helpers (`ws-connect`, `ws-send`, `ws-receive`, `ws-close`, `ws-on-message`, `ws-on-close`), and TCP socket/probe APIs (`tcp-probe`, `tcp-connect`, `tcp-listen`, `tcp-write`, `tcp-read`, `tcp-end`, `tcp-close`, `tcp-address`, `tcp-server-close`).

2. **Scripting Standard Libraries and Prelude (`stdlib/{bytes,bigint,json,script-utils,script}.eli`)**:
   - `eliscript/bytes` (`stdlib/bytes.eli`): `Uint8Array` byte-buffer creation, UTF-8/ASCII encoding and decoding, comparison (`bytes-compare`, `bytes-equal?`), binary search (`bytes-index-of`), big/little-endian integer reads & writes (`bytes-read-u16-be`, `bytes-read-u32-be`, `bytes-read-u32-le`, `bytes-read-u64-le`, `bytes-write-u16-be`, `bytes-write-u32-be`, `bytes-write-u32-le`), mutation/copy (`bytes-set!`, `bytes-copy`), hex/Base64 conversions, and persistent Vector conversions.
   - `eliscript/bigint` (`stdlib/bigint.eli`): `BigInt` construction, arithmetic (`bi+`, `bi-`, `bi*`, `bi-div`, `bi%`), bitwise operations (`bi-and`, `bi-or`, `bi-xor`, `bi-not`, `bi-shl`, `bi-shr`), comparisons, formatting, safe `Number` conversion (`bi->number`), and fixed-width clamping (`bi-u32`, `bi-u64`, `bi-i64`).
   - `eliscript/json` (`stdlib/json.eli`): preserves all existing `parse-json` and `stringify-json` contracts while adding `json-parse-result`, `json-parse`, and `json-stringify` (with `:key-fn` and `:pretty` / `:sort-keys` options).
   - `eliscript/script` (`stdlib/script.eli` backed by `stdlib/script-utils.eli`): a pure barrel module re-exporting core sequence, collection, math, set, string, regex, JSON, byte, BigInt, time/async (`now-ms`, `now-iso`, `sleep`), Result, printing (`println`, `eprintln`), type/parsing helpers (`string?`, `number?`, `boolean?`, `int?`, `safe-int?`, `finite-number?`, `fn?`, `parse-int`, `parse-float`, `char-from-code`, `code-point->string`), and assertions (`insist`, `fail`, `assert-eq`, `assert-ne`, `assert-match`, `assert-rejects`, `assert-throws`) with `0190` export-level tree-shaking in `eliscript-build`.

3. **Compiler Module-Location Intrinsics (`(module-file)` and `(module-dir)`)**:
   - Implemented identically across both the Seed Emacs Lisp compiler (`compiler/`) and the Self-hosted Eliscript compiler (`bootstrap/compiler/`).
   - Zero-argument special intrinsics (`0` arguments enforced at compile time) lowered without expanding the IR node-kind inventory and emitted without `node:*` imports via portable `import.meta.url` resolution. When invoked under `eliscript-run` (`ELISCRIPT_RUN_OUT_DIR` / `ELISCRIPT_PROJECT_ROOT`), they resolve back to the real `.eli` source file and source directory so repository root discovery remains reliable even when built into temporary or `--work-dir` directories.

4. **First-Class Script Runner (`bin/eliscript-run`, `bootstrap/host/run-cli.eli`)**:
   - Discovers the project root automatically (`--root`, or nearest `eliscript.json` / `package.json` / `.git`, or the entry directory), compiles into a per-invocation isolated build directory (either OS temp or inside `--work-dir <dir>`), sets `ELISCRIPT_ENTRY_FILE`, `ELISCRIPT_PROJECT_ROOT`, and `ELISCRIPT_RUN_OUT_DIR`, executes under `bun` or `node` forwarding `-- args...` and exit status, and cleans temporary directories on exit or signal.
   - Supports `--compile-only <empty-dir>`, rejecting non-existent, non-directory, or non-empty target directories with non-zero exit status while preserving existing contents.

5. **Pure-Lisp Static Guard (`ELI-L0010` / `eliscript-check --no-js-interop`)**:
   - Adds lint rule `ELI-L0010` (`unscoped-js-interop`) identically in both `compiler/eliscript-analyzer.el` and `bootstrap/compiler/analyzer.eli`.
   - Defaults to `"off"` so existing `--lint` and `--strict` runs remain backward-compatible; `--no-js-interop` (or explicit rule configuration) elevates `ELI-L0010` to `"error"` and reports diagnostics on direct `node:*` imports, unscoped `js-*` / `js*` / `new` forms, and unshadowed host JS global namespace accesses (`globalThis/*`, `Object/*`, `Array/*`, `Buffer/*`, `JSON/*`, `Math/*`, `Date/*`, etc.).
   - Supports explicit host-boundary whitelisting via `eliscript.json` `lint.allowJsInterop` / `lint.overrides` and CLI `--allow-js-interop <pattern>` flags so isolated native interop probes can opt in while the rest of a project stays strictly pure Lisp.
