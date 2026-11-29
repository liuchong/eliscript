# 0191: Pure-Lisp CLI Script Platform, Standard Libraries, Unified Runner, and JS-Interop Lint Guard

- Status: stable
- Implementation: implemented

## Summary

Completes an idiomatic, pure-Lisp engineering and automation scripting surface across four coordinated layers without introducing handwritten host JavaScript into user scripts or breaking existing compatibility contracts:

1. **Native CLI Platform Packages (`platform/{path,fs,process,exec,crypto,cli}.eli`)**:
   - Exported as `eliscript/platform/path`, `eliscript/platform/fs`, `eliscript/platform/process`, `eliscript/platform/exec`, `eliscript/platform/crypto`, and `eliscript/platform/cli` (each with `.mjs` aliases).
   - Encapsulate host `node:*` bindings inside the platform boundary and enforce a pure-Lisp data contract at all exported boundaries: inputs and options accept Lisp primitives, keywords, persistent Vectors/Lists, and persistent Maps (or keyword tail arguments for options); outputs return primitives, `Uint8Array` byte buffers, persistent Vectors, persistent Maps, or canonical `eliscript/result` values.
   - Support bounded reads (`:max-bytes`, `:fatal-utf8`, `:ignore-bom`), atomic writes (`write-text-atomic`), streaming file digests (`sha256-file`), timeout- and byte-bounded process execution (`exec-sync`, `exec-async`, `exec-bounded`), and declarative CLI argument parsing (`parse-cli-args`, `cli-help-text`).

2. **Scripting Standard Libraries and Prelude (`stdlib/{bytes,bigint,json,script-utils,script}.eli`)**:
   - `eliscript/bytes` (`stdlib/bytes.eli`): immutable/controlled `Uint8Array` creation, UTF-8 encoding/decoding, slicing, concatenation, equality, hex conversion, and persistent Vector conversions.
   - `eliscript/bigint` (`stdlib/bigint.eli`): `BigInt` construction, arithmetic (`bi+`, `bi-`, `bi*`, `bi-div`, `bi%`), bitwise operations (`bi-and`, `bi-or`, `bi-xor`, `bi-not`, `bi-shl`, `bi-shr`), comparisons, formatting, safe `Number` conversion (`bi->number`), and fixed-width clamping (`bi-u32`, `bi-u64`, `bi-i64`).
   - `eliscript/json` (`stdlib/json.eli`): preserves all existing `parse-json` and `stringify-json` contracts while adding `json-parse-result`, `json-parse`, and `json-stringify` (with `:key-fn` and `:pretty` / `:sort-keys` options).
   - `eliscript/script` (`stdlib/script.eli` backed by `stdlib/script-utils.eli`): a pure barrel module re-exporting core sequence, collection, string, regex, JSON, byte, BigInt, Result, and assertion primitives with `0190` export-level tree-shaking in `eliscript-build`.

3. **Compiler Module-Location Intrinsics (`(module-file)` and `(module-dir)`)**:
   - Implemented identically across both the Seed Emacs Lisp compiler (`compiler/`) and the Self-hosted Eliscript compiler (`bootstrap/compiler/`).
   - Zero-argument special intrinsics (`0` arguments enforced at compile time) lowered without expanding the IR node-kind inventory and emitted without `node:*` imports via portable `import.meta.url` resolution.

4. **First-Class Script Runner (`bin/eliscript-run`, `bootstrap/host/run-cli.eli`)**:
   - Discovers the project root automatically (`--root`, or nearest `eliscript.json` / `package.json` / `.git`, or the entry directory), compiles into a per-invocation isolated temporary directory, executes under `bun` or `node` forwarding `-- args...` and exit status, and cleans temporary directories on exit or signal.
   - Supports `--compile-only <empty-dir>`, rejecting non-existent, non-directory, or non-empty target directories with non-zero exit status while preserving existing contents.

5. **Pure-Lisp Static Guard (`ELI-L0010` / `eliscript-check --no-js-interop`)**:
   - Adds lint rule `ELI-L0010` (`unscoped-js-interop`) identically in both `compiler/eliscript-analyzer.el` and `bootstrap/compiler/analyzer.eli`.
   - Defaults to `"off"` so existing `--lint` and `--strict` runs remain backward-compatible; `--no-js-interop` (or explicit rule configuration) elevates `ELI-L0010` to `"error"` and reports diagnostics on direct `node:*` imports and unscoped `js-*` / `js*` forms.
