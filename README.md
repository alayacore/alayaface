# AlayaFace

[![CI](https://github.com/wallacegibbon/alayaface/actions/workflows/ci.yml/badge.svg)](https://github.com/wallacegibbon/alayaface/actions/workflows/ci.yml)

**English** · [中文](README.zh-CN.md)

A Tauri GUI frontend for [AlayaCore](https://github.com/alayacore/alayacore).
Built with **Elm** for the frontend and **Rust** for the Tauri backend.

## Architecture

The codebase is three parallel source trees: **src-elm/** — a pure Elm
frontend (no npm, no bundler), with domain modules (App, Plan, Session,
Overlay) and a thin JS bridge (`transport.js`) that abstracts the backend
transport (Tauri IPC or HTTP/WebSocket); **src-tauri/** — the Rust Tauri
backend (IPC commands, session lifecycle, frame protocol); and **src-go/** —
a Go backend (HTTP + WebSocket) that serves the same Elm client and is a
port of the Rust backend, so either backend can run the app. Both backends
speak AlayaCore's frame protocol to an AlayaCore subprocess over stdin/stdout;
the Elm core has no Tauri dependencies and is platform-agnostic.

### Data Flow

```
AlayaCore (subprocess)
    │  stdout: frames
    ▼
backend reader (reader.rs / internal/session/reader.go)
    │  app.emit("tlv-frame") or hub.Broadcast("tlv-frame")
    ▼
transport.js → listen("tlv-frame")   ← Tauri event or WS /ws push
    │
    ▼  Elm port
Main.elm → subscriptions → Ports.onFrame → FrameEvent raw
    │
    ▼  Decode + handle
Handlers.elm → handleFrameEvent → update SessionState
    │
    ▼  Render
Main.elm → view → HTML
```

## Requirements

- [Elm](https://elm-lang.org/) 0.19.3 (`elm` in PATH)
- [elm-test](https://elm-test.readthedocs.io/) for running the Elm test suite
- [Rust](https://www.rust-lang.org/) with Cargo
- [AlayaCore](https://github.com/alayacore/alayacore) binary (`alayacore` in PATH or `ALAYACORE_BIN` env var)
- Linux: `libwebkit2gtk-4.1-dev`, `libgtk-3-dev`, etc. (see [Tauri prerequisites](https://v2.tauri.app/start/prerequisites/))
- [Go](https://go.dev/) 1.22+ (Go backend only)

## Quick Start

```bash
make run     # Tauri desktop app
make run-go  # Go backend (browser: http://127.0.0.1:8765, binds 0.0.0.0)
```

### Individual commands

```bash
make elm      # Compile Elm frontend only (src-elm/ → elm.js)
make run      # Compile Elm + launch Tauri
make dev      # Alias for run
make build    # Release build
make test     # Run Rust unit tests + Elm tests
make clean    # Remove build artifacts
make run-go   # Go backend: serves the Elm client + RPC/WS API
make build-go # Build Go backend binary
make test-go  # Run Go unit tests
make clean-go # Remove Go build artifacts
```

### Manual build

```bash
cd src-elm && elm make src/Main.elm --output=elm.js
cd ../src-tauri && cargo run
```

## Go Backend (browser / HTTP)

The same Elm client also runs against a Go backend (`src-go/`) that
hosts the frontend and implements the equivalent of the Tauri commands as
an HTTP API. `transport.js` auto-detects the runtime: with `window.__TAURI__`
present it uses Tauri IPC, otherwise it uses `fetch` + WebSocket.

```bash
make run-go
# open http://127.0.0.1:8765/ (local) or http://<host>:8765/ (LAN)
```

The server binds `0.0.0.0:8765` (all interfaces), so it can be reached
over SSH port forwarding (`ssh -L 8765:localhost:8765 <host>` then open
`http://127.0.0.1:8765/`) or directly on the LAN — handy for dev/debug.

Options:

```
alayaface-server --addr 0.0.0.0:8765 --static ../src-elm [--token <token>] [--config-path <dir>] [--allow-host <host>]
```

`--config-path <dir>` overrides the base config directory (normally
`$HOME/.alayaface`); presets, sessions, global/asr config and the
content object store all live under `<dir>`. Useful for keeping
multiple isolated installs on the same machine (e.g. one per
client/server deployment). A leading `~` is expanded against `$HOME`
(so `--config-path ~/.alayaface-test` is shorthand for the absolute
path). Available on both backends — the Tauri desktop app takes the
same flag (`alayaface --config-path <dir>`).

> ⚠️ With `0.0.0.0` and no `--token`, anyone who can reach the port can
> create sessions and read/write files via the API. Add `--token <t>` when
> the port is exposed beyond localhost/SSH. The token is injected into the
> served page (`<meta name="alayaface-token">`) and `transport.js` attaches
> it automatically (RPC `Authorization: Bearer`, WS `?token=`), so the
> browser client works unchanged; anyone who can fetch the page itself
> also gets the token (the page is the credential).
>
> Requests that come from a browser are additionally checked against a
> same-origin policy (`internal/server/authz.go`): a cross-origin or
> `Sec-Fetch-Site: cross-site` call to `/rpc` or `/ws` is refused with 403,
> and a browser-originated RPC must post `application/json`. Without this,
> any page the user visits could drive the API as a CORS "simple request"
> (the browser sends such a POST before CORS is consulted, and CORS only
> hides the *response* — the command still runs, and several commands write
> or delete files). Non-browser clients (curl, scripts) send no `Origin`,
> are unaffected, and are governed by `--token` alone.
>
> Same-origin checks compare two headers, and a DNS-rebinding page (an
> attacker domain resolving to `127.0.0.1`) controls both. `--allow-host`
> pins the `Host` header and is the actual defense: pass the name(s) real
> clients use, e.g. `--allow-host 192.168.1.20:8765` (repeatable; a bare
> host matches any port; `*` disables the restriction). The server warns at
> startup when it is bound to a non-loopback address with no `--token`.

- Commands: `POST /rpc/{command}` with JSON args (mirrors Tauri `invoke`).
- Events: WebSocket `GET /ws` pushes `{type, payload}` messages
  (`tlv-delta`, `tlv-frame`, `core-status`).
- See `docs/go-backend.md` for the full API mapping and design
  (historical phase records: `docs/archive/TODO.md`).

## Plan Mode (DAG task planning & execution)

Plan Mode turns a big task into a dependency graph that AlayaFace executes
for you:

1. **Plan**: in any session, ask the model to decompose the task and output
   a fenced ```json block (schema in `docs/plan-mode.md` §5). The plan is
   auto-created when the block explicitly carries the top-level
   `"type": "alayaface-plan"` marker, so ordinary ```json code samples never
   trigger it.
2. **Save**: the plan is validated (unique ids, deps exist, no cycles),
   normalized, and written to `~/.alayaface/sessions/<originSessionId>/plans/<planId>/<planId>.json`
   (every plan lives inside the session that created it).
3. **Run**: each plan opens in its own **window** (like a session window —
   drag / resize / close, and the ⚙ menu lists all open plans). The DAG is
   shown in the window; **Run** launches each task in its own session window
   — the **top-level plan waits for your Run click; sub-plans auto-run**.
   **Clicking a node opens its session** (focusing it, or automatically
   resuming it from disk if it was closed / after a restart — bindings are
   persisted in `<plan>.run.json`), respecting dependencies and parallelism
   (`concurrency`, default 8). Tasks run under their node-level `preset` /
   `tools` (see below) with tool confirmation auto-approved.
4. **Retry**: failed tasks record the failure reason and attempt number
   (shown on the node and in the detail panel), auto-retry up to
   `max_attempts` (default 3, 2s backoff), then mark dependents **Blocked**.
   Failed/canceled nodes can be retried manually. Run state persists to
   `<plan>.run.json` — **Load run** resumes unfinished tasks after a restart.

### Presets and tool sets

- `~/.alayaface/presets/<name>/` bundles a model list (`model.conf`), MCP
  servers (`mcp.conf`) and AlayaFace-owned `settings.conf`
  (`tool_confirm`, `builtin_tools`, `reasoning_level` 0|1|2,
  `system_prompt`) — edit via **Preset Manager** → Edit → Settings.
- The **model editor** shows every `model.conf` field AlayaCore knows —
  `name`, `protocol-type`, `base-url`, `api-key`, `model-id`,
  `context-limit`, `max-tokens`, `reasoning-field` and the per-level
  `reasoning-0/1/2` provider JSON — because the editor writes the whole file:
  a field it did not carry would be deleted from your `model.conf` on the next
  save. Keys newer than this build are carried through untouched rather than
  dropped (`src-elm/src/Session/ModelConfig.elm`, checked by
  `make check-schema`).
  The four fields AlayaCore *requires* (`protocol-type`, `base-url`,
  `api-key`, `model-id`) cannot be saved empty for the same reason: a model missing one
  is skipped at load and then reads as absent, and the error only arrives after
  the file was written. `name` is not required, so a nameless model stays
  editable and simply shows its `model-id` in the list instead of a blank row.
- `~/.alayaface/preset_order.conf` records the **display order** of the
  preset list (a JSON array of names) — reorder presets by dragging the
  ⠿ handle in **Preset Manager**; presets missing from the file are
  appended alphabetically, so nothing is ever hidden.
- `~/.alayaface/global.conf` is the **cross-preset global config overlay**
  (applies to every preset): currently `recursion_limit` (default 8) —
  edit via ⚙ → **Global config**. Plan Mode recursion is bounded by it:
  node sessions of a plan whose depth (top-level = 1, each sub-plan +1,
  persisted in the plan's `meta.json`) exceeds the limit get **no plan
  system prompt**, so the model stops creating sub-plans.
- Built-in tools are passed to AlayaCore as `--builtin-tools=id1,id2,...`
  on session start (empty = all tools). Per preset (Settings editor) or
  per plan node (`tools` field).
- Seed presets are created on first run: `Simple` (everyday chat and light
  tasks), `Complex` (heavy, multi-step and research tasks — prefers a plan)
  and `Talk` (voice-first, one short spoken answer). All three start with the
  full built-in tool set. Copy/rename them in the Presets manager; plan nodes
  select one via `"preset": "Name"`.

**Plan recursion is model-autonomous**: only the **top-level plan** needs
your Run click; every **sub-plan** (a node's model outputting another plan
JSON) is auto-created **and auto-runs** — node sessions execute with tools
auto-approved, so the top-level Run click is the single human gate for the
whole delegated subtree.

**AlayaCore is never modified** — every capability difference is expressed
through spawn arguments and preset config files.

**Plan node sessions are isolated**: every node of a plan runs with cwd
`sessions/<originSessionId>/plans/<planId>/work/` (created by the backend
on spawn), so tasks exchange files within the plan while plans stay
isolated from each other and from the backend's directory. **No task
timeouts** (removed in the R-series refactor): a hung node stays Running
until the user stops it or the session disconnects.

**Output injection**: a downstream node prompt may reference an upstream
task's result with `{{<taskId>.output}}` (e.g. `{{t1.output}}`); when the
downstream node launches, the template is replaced with the upstream
task's final answer (recorded on success, persisted in
`<plan>.run.json`, so it survives restarts). The node detail panel shows
each node's recorded output.

**Session close is cancel-first**: `close_session` now sends CI `cancel`
(AlayaCore aborts the running task and auto-saves the conversation up to
the cancel point), then `save`, then closes stdin — the child exits
immediately instead of draining a long task to completion. This is what
makes **Stop** actually stop every running node: a running task is
aborted (history kept up to the cancel point), not allowed to finish.
SIGKILL only after a 5s grace period. (AlayaCore itself is untouched;
`cancel` and `save` are its own commands.)

## Windows and solo view

Every session and every plan is a window on one infinite canvas: drag a title
bar to move it, drag an edge to resize it, right-click the empty background for
the global menu, wheel on the background to zoom (the whole board scales, the
windows reflow with it).

What a window shows always spans the window: messages, message blocks and the
input box grow as you drag it wider, with no reading-column cap that leaves the
text at its old width inside a bigger frame — the width is yours to choose, by
resizing. A block is bounded by a rule above and below it, never down its
sides, and its text sits on that rule's edge: the horizontal padding that kept
text off a side border went with the border. Only the window's own inset from
its frame stays.

### What a window is called

A session window is titled by **its name**: `<name> — <model>`. That name is
yours. The first thing you type into a session becomes it, and **✎ Rename** in
the Session Manager replaces it with whatever you would rather call that work.
It belongs to the session rather than to a window or to a fork of it, so it
survives a re-run and a restart — and once you have committed the editor, nothing
derives over it again, even if you type back the very words it suggested.

A session you never named and never sent a prompt in shows what it always
showed: `Session <n>` in its bar, an 8-character id in the manager. That number
is a seat assignment for the page currently open, which is exactly why the list
uses the id instead of it, and why naming a session is worth one keystroke. Plan
node sessions are never named — their `[Plan · planId/nodeId]` badge already says
what they are.

The Session Manager filters by name and sorts what it matches alphabetically. It
matches the id too, so a session you have not named is still findable. A name is
capped at 120 characters in storage and truncated by width on screen, with the
whole name and the id in the tooltip: a name you cannot read is never a name you
have lost.

**Solo view** is a presentation mode for one window at a time: it fills the
viewport, and every other window stops being drawn.

| | |
|---|---|
| Enter | `⤢` in a window's title bar (sessions and plans both), the global menu's **Solo window**, or `Ctrl+Shift+F` for the window you are looking at |
| Leave | **by pointer only**: the same button (`⤡`) or the global menu's **Exit solo** |
| What stops | panning, window dragging, resizing, wheel zoom, the plan info window — the panel is the viewport, so those gestures have nothing to act on |
| What does **not** stop | everything else. Streaming, running tasks, tool confirmations, MCP authorisation, plan execution, version freezes all keep going: solo hides windows, it never closes one |

While a window is solo the title bar shows what is behind it — `Canvas · 2
running · 1 waiting`. The numbers count *hidden* windows: `waiting` is one with
an open prompt (a tool confirmation, a close or cancel confirmation, the file
picker, the model selector, MCP init/auth, a media preview), highlighted because
a session blocked on an invisible dialog would otherwise stall unnoticed;
`running` counts hidden windows with a task in flight. Clicking the control
returns to the canvas, where that prompt is waiting.

**The board is remembered** (`~/.alayaface/ui.conf`). Move a window, resize it,
pan or zoom, put one solo — and a restart (of the page, the backend, or the
machine) puts it back exactly there: every window's position and size, the canvas
pan and zoom, and which window was solo, so reopening a session from the Session
Manager returns it full-screen in solo as you left it. Three things are
deliberately not remembered: the **stacking order** (which window is on top
follows creation order in the new session — importing an old z would resurrect a
model of the board that no longer exists), a **deleted** session (its memory goes
with its directory), and any stored rectangle that is too small to use — that one
window falls back to the normal placement rule instead of coming back unusable.
The store is capped at the 200 most recently moved windows; the ones currently
open are never dropped. Two clients on one backend each write the whole file, so
the last one to move a window wins (the other tab rewrites it on its next move).

**No keyboard chord leaves solo** — deliberately. The keyboard is where typing
and reflexes live, and the two keys that used to do it were both accidents:
`Ctrl+W` (a reflex borrowed from the browser) used to close the topmost window,
so it could take a session out of the board; `Esc` is the universal "get me out
of here". Today `Ctrl+W` is inert, `Esc` closes an open overlay and then stops,
and `Ctrl+Shift+F` ENTERS solo but a second press does nothing — entering is a
request, leaving is a button.

So closing a window is the `✕` button's alone: visible, per window, always asking
first (Close keeps the conversation on disk and resumable; Close and Delete
removes the files). Leaving solo is the `⤡` button's or the menu item's — and in
solo there is no `✕` at all: the bar carries only those two controls, because
closing the session you are looking at while the rest of the board is invisible
is the one accident this view must not offer. Leave solo and the `✕` is back
where you left it. A window can still die under solo (a delete from the Session
Manager, an ownership-graph cascade), and the view then exits itself, so it can
never point at a window that is gone.

Solo stores nothing of its own: the layout it returns to is exactly the layout it
came from, because entering solo changes no rect. What solo *is* remembered through
is the board store — `ui.conf` carries which window was solo, and since sessions do
not auto-reopen, that key lands as a **pending intent** which attaches the moment
the window is created again (see `docs/solo-view.md`). A restart therefore shows the
canvas until you reopen the session, and then it comes back solo as you left it.
Leaving solo clears the intent, so a solo entered three restarts ago cannot hijack a
session the user never asked to be alone.

## Automated E2E (headless browser, no real model)

`make e2e` runs a full Plan Mode browser test — no GUI, no real model:

- builds `fakecore` (scriptable alayacore stand-in) + the Go backend,
  launches system Chrome headless via `puppeteer-core` (install once:
  `cd e2e && npm install`)
- walks the real UI: New Session → prompt → fakecore answers with a
  fenced plan JSON → the Plan window **auto-creates** (R2, no button) →
  Plan window DAG → concurrency override → **Run** → nodes succeed (t2
  fails once via a marker, then auto-retries) → run completes → status
  bar shows Completed → clicking a node activates its session with the
  assistant reply; Stop / resume / Browse-import / marker-rejection paths
  are covered too
- asserts via DOM selectors, saves screenshots to a temp artifact dir
  (removed on exit; `ALAYAFACE_KEEP_ARTIFACTS=1` keeps them for debugging),
  and cleans up the server/Chrome/tmp dir — Ctrl-C also kills the backend
  child so no orphan server is left behind

This already caught real bugs that unit tests missed (see
`docs/archive/TODO.md` P15).
It does **not** cover real-model behavior — that still needs an OpenAI
compatible API key (or a local `.gguf`) for `manual-acceptance.md`.

## CI (GitHub Actions)

`.github/workflows/ci.yml` runs on push to `main` and on pull requests:
**Go** (`go vet` + `go test -race`), **Elm** (`elm make` + `elm-test`),
**Tauri/Rust** (`cargo test` + `cargo build` — full app compile), and a
full **E2E** job (Go backend + fakecore + headless Chrome, running both
`plan-e2e.mjs` and `restart-e2e.mjs`). Status badge at the top of this
file.

## Wire Protocol

AlayaFace communicates with AlayaCore via frames over stdin/stdout. A frame is
**one line**: a two-byte tag followed by a JSON value (`[tag][value]\n`); the
control frames `UE` and `CE` carry no value. See the
[adapter guide](../alayacore/adapter-guide/README.md) for the full protocol
specification.

Key tags (protocol v17 — every content/function frame's value is JSON, and
the concrete kind travels inside it as a content item's `"type"`):

| Tag | Direction | Description |
|-----|-----------|-------------|
| UX  | both      | User content — JSON content item (`{"type":"text","text":...}`, `{"type":"image","uri":...}`, …); on stdout it is the echo of a user message |
| UE  | stdin     | User message end (flush) |
| CI  | stdin     | Command input (JSON: command_id, name, args) |
| CE  | stdin     | Input end — no more prompts, commands may still follow (protocol v12; AlayaFace has no use for it, see plan-mode.md §8.8) |
| Ax  | stdout    | Assistant content streaming delta (`"type"` is `text` or `reasoning`) |
| AX  | stdout    | Assistant content complete/authoritative (empty when deltas preceded it) |
| Af  | stdout    | Tool argument streaming delta |
| Uf  | stdout    | Tool result preview snapshot (ephemeral, display-only; UF overwrites) |
| AF  | stdout    | Tool call lifecycle (JSON: call_id, name, input) |
| UF  | stdout    | Tool result (JSON: call_id, output, is_error) |
| CO  | stdout    | Command output (JSON: command_id, result, is_error; a failed `result` is `{code,message}`) |
| SM  | stdout    | System message (JSON: `{"type":...,"data":...}`) |

Output content/function frames carry the history id as the JSON top-level
`"id"` (an ordinary field — there is no NUL-delimited prefix any more), and
the tool-call id is `"call_id"`. The command plane's id is `"command_id"` —
the two are different values in different planes and are never compared.

The session reports its lifecycle in `SM {"type":"session",...}`: `ready` when
it can accept prompts, and — since protocol version 12 — `closed` as its last
frame. Both backends pin the version they implement
(`SUPPORTED_MESSAGE_VERSION`) and refuse a core that announces another one;
`make check-protocol` compares that pin, the tag table above, the states
AlayaCore broadcasts and the commands AlayaFace sends against AlayaCore itself
(or against `testdata/alayacore-*.txt` where the core is not checked out).

## Debugging

Frame logs are printed to stderr with the `[wire]` prefix:

```
[wire] << abc-123 AX 0b
[wire] >> abc-123 CI 44b {"command_id":"a1","name":"cancel","args":""}
[wire] << abc-123 SM 80b {"type":"task",...}
```

These appear in the terminal when running `cargo run`.

## Porting to Web / VS Code

The Elm core is platform-agnostic (`Session/` modules have no Tauri
dependencies), and `transport.js` already abstracts the backend transport:

- With `window.__TAURI__` → Tauri IPC (`tauriTransport`)
- Without it → `fetch POST /rpc/{command}` + WebSocket `/ws`
  (`httpTransport`, used by the Go backend)

To port to another target (e.g. VS Code postMessage), add another
transport implementation at the top of `transport.js`; the Elm ports and
`Session/` modules remain unchanged.
