# Platform Packages

[Project README](../README.md) | [Runtime](../runtime/README.md) |
[Specifications](../specs/README.md)

Platform packages expose concrete JavaScript host facilities without adding
them to the portable language core. They never select a browser or worker
global implicitly. Applications pass a host object and an explicit grant list,
then pass the resulting frozen token only to code that needs that authority.

All platform modules in this directory (`browser.eli`, `http.eli`, `worker.eli`,
and the CLI automation modules `cli.eli`, `crypto.eli`, `exec.eli`, `fs.eli`,
`net.eli`, `path.eli`, `process.eli`, and `zlib.eli`, alongside the host runtime
adapters `bun.mjs`, `node.mjs`, and `deno.mjs`) are maintained as `.eli` sources in Git and
materialized/compiled to `.mjs` during `make bootstrap-backends` (with zero
tracked `.mjs` files in the repository). Both extensionless package subpath
imports (`(import "eliscript/platform/browser" ...)`,
`(import "eliscript/platform/fs" ...)`) and explicit `.mjs` specifiers are
supported.

## Browser

From Eliscript (extensionless or `.mjs` subpath):

```elisp
(import "eliscript/platform/browser"
        browserCapabilities browserDocument browserFetch)

(let* ((capabilities (browserCapabilities globalThis ["document" "network"]))
       (root (js-call (browserDocument capabilities) :querySelector "#app"))
       (response (await (browserFetch capabilities "/articles.json"))))
  response)
```

Or from JavaScript ESM:

```js
import {
  browserCapabilities,
  browserDocument,
  browserFetch,
} from "eliscript/platform/browser.mjs";

const capabilities = browserCapabilities(globalThis, ["document", "network"]);
const root = browserDocument(capabilities).querySelector("#app");
const response = await browserFetch(capabilities, "/articles.json");
```

Available grants are `clock`, `document`, `network`, `randomness`, and
`timers`. Omit a grant and its operation fails with `missing-capability`.

## Worker

The reference Emacs compute worker appends a request context whose
`capabilities` field grants only `progress` and `cancellation`:

```elisp
(import "eliscript/platform/worker" workerCancelled workerProgress)

(defun index (values context)
  (if (workerCancelled (get context :capabilities))
    nil
    (progn
      (workerProgress (get context :capabilities) {:stage "indexing"})
      (length values))))
(export index)
```

The same package re-exports the canonical worker value-codec and chunk-stream
APIs (`worker.eli`). Exact semantics and limitations are specified in
[0126](../specs/0126-explicit-host-capability-packages.md).

## CLI Scripting Modules

For command-line tools and repository automation running directly on Bun or
Node (`eliscript-run` or `eliscript-build`), pure-Lisp boundary packages wrap
host `node:*` and Web APIs and accept/return persistent Vectors, persistent Maps,
`Uint8Array` bytes, and `eliscript/result` values without exposing raw `js-*`
helpers in user scripts:

- `eliscript/platform/path`: pure path resolution, joining, normalization, and `file://` URL conversion (`path-join`, `path-resolve`, `path-dirname`, `path-basename`, `path-extname`, `path-relative`, `path-normalize`, `path-absolute?`, `path-file-url->path`, `path->file-url`, `path-sep`, `path-delimiter`).
- `eliscript/platform/fs`: bounded UTF-8/binary reads (`read-text`, `read-bytes`), `:mode`-aware & atomic writes (`write-bytes-atomic`, `write-text-atomic`, `fsync`), `stat`/`lstat` (`:mode`, `:ino`, `:dev`), `read-dir`, `copy-dir` (with `:filter`), `chmod`, `symlink`, `readlink`, `hardlink`, `access?`, `executable?`, `mkdir`, `mkdtemp`, `copy-file`, `rename`, `rmdir`, and `rm`.
- `eliscript/platform/process`: `argv`, `raw-argv`, `cwd`, `chdir`, persistent `env`, `env-get`, `env-require`, `env-set`, `env-unset`, `kill`, `tmpdir`, `homedir`, `cpu-count`, `os-type`, `os-release`, `runtime-version`, `on-signal`, `entry-file`, `project-root`, `main-module?`, `platform`, `arch`, `pid`, `executable-path`, `hrtime-ns`, `write-stdout`, `write-stderr`, `write-stdout-bytes`, `write-stderr-bytes`, `set-exit-code`, and `exit`.
- `eliscript/platform/exec`: synchronous/bounded process execution (`exec-sync`, `exec-async`, `exec-bounded` with `:stdio`, `:detached` process-group cleanup, `:kill-signal`, `:elapsed-ns`) plus interactive `spawn` handles (`child-pid`, `child-write`, `child-close-stdin`, `child-read-stdout`, `child-read-stderr`, `child-read-line`, `child-wait`, `child-kill`, `child-alive?`).
- `eliscript/platform/crypto`: `sha256-hex`, `sha512-hex`, streaming `sha256-file`, `random-bytes`, and `random-uuid`.
- `eliscript/platform/cli`: declarative command-line option/positional flag parsing (`parse-cli-args`, `cli-help-text`).
- `eliscript/platform/zlib`: binary compression and decompression (`deflate`, `inflate`, `gzip`, `gunzip`).
- `eliscript/platform/http`: preserves standalone `globals` / `readHttpGlobal` while adding async `http-request`, loopback HTTP/WebSocket `http-serve`, and WebSocket helpers (`ws-connect`, `ws-send`, `ws-receive`, `ws-close`, `ws-on-message`, `ws-on-close`).
- `eliscript/platform/net`: TCP probing, client sockets, and loopback/server listeners (`tcp-probe`, `tcp-connect`, `tcp-listen`, `tcp-write`, `tcp-read`, `tcp-end`, `tcp-close`, `tcp-address`, `tcp-server-close`).

See [0191](../specs/0191-pure-lisp-script-platform-and-cli-runner.md) for the
complete contract and option maps.

## License

All files in `platform/` are governed by `GPL-3.0-or-later`
([`../LICENSE`](../LICENSE)) **with the Eliscript Runtime Library Exception**
([`../COPYING.RUNTIME`](../COPYING.RUNTIME)) under Section 7 of the GNU GPLv3.
