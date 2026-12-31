# Plan Mode Design Document (AlayaFace)

> Status: **Implemented (P0–P11 done; includes several review-round fixes)**.
> Development history (all phases done) lives in `docs/archive/TODO.md`.
> This document is the single authoritative design source for Plan Mode;
> This document is the reference; the phase-by-phase task records were archived to `docs/archive/` after completion.
> Deviations from the design are annotated (e.g. NodeStatus gained `Waiting`,
> session creation is serialized).

---

## 1. Overview

Add **Plan Mode** to AlayaFace: let the model decompose a large task into a
**DAG (directed acyclic graph)** produced as JSON; AlayaFace is responsible for:

1. **Producing correct JSON**: capture the plan from the model output → decode → validate (dependencies exist, acyclic, unique ids) → normalize → **writable to a file**;
2. **Visualization**: show the DAG to the user as SVG; **each task node is clickable and opens the corresponding session window for details**;
3. **Execution**: a DAG Runner (**pure Elm state machine**) parses the JSON, detects parallel tasks, and creates/drives the corresponding sessions;
4. **Failure retry**: records the failure reason and **which attempt failed**, auto-retries up to the limit, and supports manual retry.

---

## 2. Project Constraints (red lines, must be honored)

| # | Constraint | Description |
|---|------|------|
| C1 | **Never modify AlayaCore** | AlayaCore is a separate repo (`~/playground/alayacore`). Even if changes are needed, they are not made in this project. All capability differences are achieved through **spawn arguments** (`--tool-confirm` / `--builtin-tools` / `--config-path` / `--model`, etc.) and **preset configs** (model.conf / mcp.conf / settings.conf) |
| C2 | **Dual-backend parity** | New commands must be implemented in both Rust (Tauri) and Go (HTTP/WS) with strictly identical JSON contracts (snake_case returns, camelCase args, no omitted null keys, error messages capitalized and identical). See `docs/go-backend.md` and `src-elm/src/Session/Protocol.elm` |
| C3 | **Elm pure logic** | Scheduling/validation/layout/state machine are all pure-function modules (`Plan/*`), fully covered by elm-test; side effects only go through `Ports.elm` ↔ `transport.js` |
| C4 | **Backward compatibility** | All new arguments are optional (default = existing behavior); new settings.conf fields default to fully enabled |
| C5 | No wheel reinvention | Session creation / prompt sending / event streaming all reuse the existing `createSession` / `sendPrompt` / `onFrame` / `onStatus` ports |

---

## 3. Current State & Design Basis (verified facts)

- **Session model**: each session = one `alayacore --rawio` child process; frame streaming; session windows can be dragged/resized/activated by click.
- **Task status**: SM message `{"type":"task","data":{in_progress, current_step, max_steps, task_error, context_tokens}}` already drives `taskRunning` / step counts (`Session/Handlers.elm handleSystemTask`).
- **Failure signals**: SM `task_error=true`, SM `type=error`, `core-status` disconnect (`connected=false`).
- **Tool sources**:
  - Built-in tools (`read`/`edit`/`write`/`shell` — the bare verbs since alayacore v24; `search_content` was retired in v25, and `rg` through `shell` covers it) are controlled by the alayacore `--builtin-tools` flag (**unspecified = all enabled**, comma list = subset, explicit empty string = no built-in tools). A name the core does not register is a **fatal startup error** (`invalid --builtin-tools: unknown built-in tool(s): …`), not a tool that is quietly left out — so a stale name here breaks the session instead of narrowing it;
  - AlayaFace passes the flag from the preset's `settings.conf` `builtin_tools`; an explicit per-session override wins, and an empty effective value means the flag is not passed (= all tools). Plan nodes narrow it per task through `tasks[].tools` (see §9);
  - External tools come from MCP (preset's mcp.conf).
- **Preset structure** (`~/.alayaface/presets/<name>/`) — **empty-shell seeds**:
  `model.conf`, `runtime.conf`, `themes/` are **not pre-created**; alayacore
  generates them on first use (verified: an empty config dir starts with zero
  errors and alayacore builds a usable local Ollama default model +
  runtime.conf); "copy an existing preset" (clone / create-session config copy)
  is the meaningful path that produces files;
  - `model.conf` — model list (capability source); missing = alayacore auto-creates defaults;
  - `mcp.conf` — MCP servers (external tool source); only copied if present;
  - `runtime.conf` — only active_model/active_theme (managed by alayacore; don't treat it as config).
    **Note: alayacore parses it as `key: value` lines, not JSON**;
  - `settings.conf` — **AlayaFace-owned, stored per preset**, `{"tool_confirm": "id1,id2", "builtin_tools": "id1,id2", "reasoning_level": 0|1|2, "system_prompt": "..."}`; not copied into session dirs; `get_global_settings(preset)` / `sync_global_settings(config, preset)` support per-preset read/write (sync has **merge semantics**: absent fields keep current values); both seed presets carry it (with the plan-mode system_prompt and `reasoning_level: 1`);
  - `themes/` — alayacore auto-creates default themes when missing.
- **create_session command**: `preset` is REQUIRED (there is no active preset); `toolConfirm` / `builtinTools` / `reasoningLevel` (0|1|2) default to the given preset's settings.conf; the system prompt (`--system`) defaults to the given preset's settings.conf `system_prompt` unless an explicit non-empty override is passed (the frontend sends only the recursion guard); **the reasoning level is passed to alayacore as `--reasoning-level=<n>`** (default 1) and persisted in `session.spawn.json` so resume re-applies it; **creating a session dir copies the given preset into `session_dir/config`** (excluding settings.conf).
- **resume_session depends on `session_dir/config`** → passing a preset path directly as configPath would break resume; the "copy template by preset name" path must be used.
- **The alayacore tool set cannot be extended on the UI side** → plan JSON can only be captured via a "fenced ```json output" or "write to a file".
- `TODO.md` / `REFACTOR.md` were originally gitignored → the `TODO.md` ignore was removed and it became version-controlled; both were archived to `docs/archive/` once the R series completed.

---

## 4. Overall Architecture & Data Flow

```
[Planner Session] model generates DAG JSON       ← recommended entry: ⚙ menu → New Session
        │  (a) ```json code block in the AT message (main path)        ▼
Plan.Detect extracts → plan window AUTO-CREATES (R2, no button)
        ▼
Plan.Types decode + normalize + validate (unique ids / deps exist / acyclic)
        ▼
Save to ~/.alayaface/sessions/<originSessionId>/plans/<planId>/<planId>.json
        ▼
Open Plan window (SVG DAG; nodes clickable)
        ▼
User clicks Run ──► Plan.Runner (pure Elm state machine)
        │   ├─ Effect: createSession {preset?, builtinTools?, toolConfirm="allow"}
        │   ├─ Effect: sendPrompt (node prompt)
        │   ├─ events: SM task / SM error / core-status → step()
        │   ├─ failure → FailureRecord{attempt, reason, at} → auto-retry ≤ maxAttempts
        │   └─ run state written back to <planId>.run.json
        ▼
Node succeeds → unlocks downstream → parallel scheduling (≤ concurrency cap)
```

> **Startup (P32)**: no session is auto-created on launch — the app starts
> on a welcome screen ("No session open — use ⚙ New Session to start")
> and the user opens a session whenever they need one. This also means
> the old startup `create_session` (which used to spin up an empty
> session window) is gone; plan auto-creation still works exactly the
> same inside any user-created session.

### Plan Session (P6 + P22 — REMOVED in R2: fixed plan mode)

**Status: removed.** The R-series refactor (R2) dropped the dedicated
"New Plan Session" entry, the `[Plan]` title prefix (`planSessionIds`),
the `builtinTools=""` planner spawn, and the role-locked planner prompt.
Every session is now plan-capable: the plan-mode contract lives in each
PRESET's `system_prompt` (settings.conf) and is injected via `--system`
on every session of that preset (the backend resolves it at creation) —
it is advisory ("complex tasks → output a plan JSON first"), with no
role lock; the model keeps its tools and may still execute directly.
Plan detection (below) works in any session, and plan-node sessions are
unaffected (the recursion guard, only for plans deeper than the global
recursion limit, is the sole frontend prompt override).

> Historical design (no longer implemented): a dedicated menu entry
> created a session with `--system` role-locked to "planner, not
> executor" + `builtinTools=""` (no built-in tools) so the planner could
> physically not execute tasks; its title carried a `[Plan]` prefix.
> P22 background: the model "forgetting its role" was caused by the
> default system prompt ("execute tasks") coming first, planner
> instructions after, and tools fully enabled.

---

## 5. DAG JSON Schema (v1)

```json
{
  "type": "alayaface-plan",
  "schema_version": 1,
  "name": "monthly-sales-report",
  "goal": "Produce a June sales analysis report",
  "concurrency": 8,
  "default_max_attempts": 3,
  "tasks": [
    {
      "id": "t1",
      "title": "Collect data",
      "prompt": "Collect June sales data from sales.db, tidy it and write to data/raw.json",
      "depends_on": [],
      "preset": "Complex",
      "tools": "read,write,shell",
      "max_attempts": 2
    },
    {
      "id": "t2",
      "title": "Analyze data",
      "prompt": "Read data/raw.json, do YoY/MoM analysis, write conclusions to data/analysis.md",
      "depends_on": ["t1"]
    },
    {
      "id": "t3",
      "title": "Write report",
      "prompt": "Write the final report.md based on data/analysis.md",
      "depends_on": ["t2"]
    }
  ]
}
```

### Field Reference

| Field | Required | Description |
|------|------|------|
| `type` | yes | Top-level marker `"alayaface-plan"` (P26, **required**, no backward compat): missing → validation error `Missing top-level "type": ...`; wrong value → `Not an AlayaFace plan: ...`; always written on save |
| `schema_version` | yes | Fixed 1 |
| `name` | yes | Plan name (used for the file-name slug) |
| `goal` | no | Overall goal, shown in the DAG view header |
| `concurrency` | no | Parallel cap, default 8 (**v1: fixed 8 in the UI, no override** — §7.1; future: dynamic from system load) |
| `default_max_attempts` | no | Node default retry cap, default 3 |
| `tasks[].id` | yes | Globally unique, non-empty |
| `tasks[].title` | yes | Node title |
| `tasks[].prompt` | yes | Full prompt sent to the node's session; may reference upstream output via `{{<taskId>.output}}` (P24: replaced at runtime with that task's final answer; can only reference tasks already declared in `depends_on`) |
| `tasks[].depends_on` | no | Dependency id list, default `[]`; references must exist, no self-dependency, overall acyclic |
| `tasks[].preset` | no | Preset name the node runs under; REQUIRED in practice — the plan contract tells the model to always set it (Simple for light subtasks, Complex for heavy ones) |
| `tasks[].tools` | no | Node-level built-in tool set override (comma list); default = preset settings.conf builtin_tools (then default = all) |
| `tasks[].max_attempts` | no | Node-level retry cap; default = default_max_attempts |

### Validation Rules (pure Elm, after decode normalize)

- ids unique & non-empty; title/prompt non-empty;
- depends_on references exist, no self-dependency; **Kahn topological sort detects cycles**;
- normalize: fill defaults, `schema_version` fixed to 1, output **normalized JSON** (that is what is saved to the file);
- validation failure → readable errors listed at the top of the DAG view (e.g. `t2 depends on nonexistent node x`, `cycle detected: t1→t2→t1`).

---

## 6. Elm Module Design (all pure logic, unit-testable)

```
src/Plan/
├── Types.elm    — Plan / TaskNode / NodeStatus / RunState / FailureRecord + JSON codec + validate/normalize
├── Layout.elm   — DAG → layering (Kahn longest path) → per-layer coordinates (x,y) for SVG rendering
├── Runner.elm   — execution state machine: step : Event -> RunState -> (RunState, List Effect)
├── View.elm     — HTML/CSS DAG canvas + floating info window (Plan / Node tabs)
└── Detect.elm   — extract ```json code blocks from assistant message text
```

### 6.1 Node State Machine

```
Pending → Starting → Running → Succeeded
              ↓          ↓
           (session create failed) Failed (attempts < maxAttempts → Waiting auto-retry → Pending; otherwise Failed terminal)
Blocked   ← any dependency Failed terminal (inherits "blocked by xx" display)
Canceled  ← incomplete nodes when user Stops / Pauses
```

> Implementation deviation: `Waiting` state introduced for the auto-retry
> backoff period (added to NodeStatus); when `ScheduleRetry` (default 2000ms)
> elapses, the `RetryNode` event returns the node to `Pending`.
> `TaskDone`/`SessionError` only take effect for `Running` nodes (idle SM task
> frames during Starting are ignored, avoiding a false task-completion).

### 6.2 Runtime Data Structures

```elm
type alias NodeRunState =
    { nodeId : String
    , status : NodeStatus
    , attempts : Int                    -- attempts so far (which run)
    , maxAttempts : Int
    , sessionId : Maybe String          -- bound session window
    , failures : List FailureRecord     -- newest first, kept cumulatively
    , startedAt : Maybe Int
    , finishedAt : Maybe Int
    }

type alias FailureRecord =
    { attempt : Int      -- which run failed (1-based)
    , reason : String    -- failure reason (SM error text / task_error / disconnect reason)
    , at : Int           -- timestamp (ms)
    }

type Effect
    = CreateSessionFor String            -- node id (carries node preset/tools/toolConfirm)
    | SendPrompt String String           -- sessionId, promptText (resolved from the plan by the runner at bind time, carried with the effect)
    | CloseSessionFor String String      -- sessionId, nodeId
    | ScheduleRetry String Int           -- nodeId, delayMs (default backoff 2000ms)
    | PersistRunState                    -- write <planId>.run.json
    | Notify String
```

### 6.3 Scheduling Rules

- `runnable` = `status == Pending && all dependencies Succeeded`;
- each step starts at most `concurrency - current Running count` → **natural parallel task detection**;
- node succeeds → recompute runnable → start downstream.

### 6.4 Events (fed to step())

- `SessionCreatedFor nodeId sessionId` → bind session → `SendPrompt`
- `TaskDone sessionId result` (SM task `in_progress:false`; `task_error` decides success/failure)
- `SessionError sessionId text` (SM error)
- `SessionDisconnected sessionId reason` (core-status connected=false; treated as failure before done)
- Manual events: `Stop` / `Pause` / `Resume` / `RetryNode nodeId` (manual retry, attempts reset and redo)

**Boot-frame gate (R5 real-core fix)**: alayacore emits a `SM task
in_progress:false` frame at session start (context 0, before any prompt) —
without a gate it is indistinguishable from a real TaskDone: the Runner
marks the just-bound node Succeeded (empty output) → `closeAndClear`
immediately issues `CloseSessionFor` (cancel-first close) → node "Canceled
right after the first prompt", run "completed" in milliseconds (reproduced
on real cores; fakecore's old boot frame lacked `in_progress` → frontend
defaulted to true → E2E never triggered). Gate: `Model.planTaskStarted :
Set String` — TaskDone is only dispatched for sessions that have seen
`in_progress:true` (a real task always starts with it, after the prompt);
the boot frame is ignored. fakecore now mirrors the frame sequence (boot
carries `in_progress:false` + emits `in_progress:true` before replying), so
E2E covers the gate.

### 6.5 Failure & Retry (requirement ③)

- failure → append `FailureRecord{attempt, reason, at}`, `attempts += 1`;
- `attempts < maxAttempts` → `CloseSessionFor` closes the old session → back to `Pending` → `ScheduleRetry` (default backoff 2s) → create a new session (**new process, clean rerun**);
- `attempts >= maxAttempts` → `Failed` terminal → direct/indirect downstream → `Blocked`;
- running nodes can be manually Retried (floating info window, Node tab);
- node cards show a retry badge (e.g. `x2`); failure reason visible on hover; the floating info window's Node tab lists the full failure history (attempt/reason/time).

### 6.6 Layout (Plan/Layout.elm)

- Kahn longest-path layering → layer = column, stacked vertically within a layer → each node `(x,y)`;
- edges are SVG cubic bezier curves;
- pure functions, test cases: diamond / chain / independent parallel graphs.

### 6.7 Capture (Plan/Detect.elm)

- `extractPlanJson : String -> Maybe String`: extract the first ```json … ``` block (unescape, strip fences);
- `hasPlanTypeMarker : String -> Bool`: whether the block's top-level `"type"` == `"alayaface-plan"` (P26);
- called on the latest assistant message at AT frame completion: **first extractPlanJson, then require hasPlanTypeMarker == True** to match (plain ```json code examples — without the marker — are ignored);
- **R2 auto-create (no button)**: a match stores `messageId → rawJson` in `Model.pendingPlanOffers` and immediately issues `PlanCreateOffer` — the Plan window opens automatically, without user confirmation. `messageBoundToPlan` (meta origin) prevents replay duplicates; a parse failure is inlined back into the session as an error message.
- **Replay suppression (P24/P26)**: resuming a session replays its history,
  including plan messages from the MIDDLE (long since completed). The
  replay marker (`Model.planReplaySessions`) is keyed by the ORIGINAL dir
  id at resume-click time, but the replayed frames carry the FRESH resumed
  id — `SessionCreated` moves the marker old→new so a replayed plan
  message never auto-creates a duplicate window/file (it shows the manual
  "Open plan" button instead).
- **P26 (ready SM)**: the marker is removed ONLY on the core's explicit
  readiness signal `SM {"type":"session","data":{"state":"ready"}}`
  (alayacore v0.62.4+, verified against the binary). Order on resume:
  boot SMs (version/task/model-list/model/reasoning-level) →
  replayed history content → **ready SM**. NO fallback: cores without the
  ready SM are unsupported (a resumed session's later LIVE plan messages
  would never auto-create). `isSessionReady` in Plan/Update.elm.
- decode/validate (`type` **required**: missing or wrong value rejected, no backward compat) → normalize → generate planId → `fs_write_file_text` writes `sessions/<originSessionId>/plans/<planId>/<planId>.json` (the plan lives inside the session that created it) → opens the Plan window.

### 6.8 Recursion: depth, global limit, auto-run

Recursion = a plan node's model answers with another plan JSON → a sub-plan
is auto-created whose origin session is that node's session. Three rules
bound and drive it:

**Depth counting (Plan.Meta, persisted in meta.json as `depth`)** — each
plan carries its OWN recursion depth counter, computed once at creation:
- top-level plan (no plan above it; origin is a plain session) → `depth = 1`;
- sub-plan (origin session is a node session of another plan) →
  `depth = parent.depth + 1` (the parent is found via the run state:
  `run.nodes[*].sessionId` / `lastSessionId` — ON-DISK ids, so resumed
  sessions match too);
- the session's recursion depth (plans above it) = `plan.depth - 1`, so a
  top-level plan's session has recursion depth 0.
- `depth` is **required** in meta.json (no backward compat — a meta that
  fails to decode is skipped by the index rebuild).

**Global recursion limit (global config overlay)** — `~/.alayaface/
global.conf` (`{"recursion_limit": 8}`) is the cross-preset global config
overlay (RPCs `get_global_config` / `sync_global_config`; edited via ⚙ →
Global config). When a plan node session is created
(`nodeSessionArgsIn`), the plan's `depth` is checked against the limit:
- `depth ≤ limit` → the node session gets its PRESET's system_prompt
  (`--system`; the backend resolves it from the preset's settings.conf),
  so its model may delegate again;
- `depth > limit` → the frontend passes a short **recursion guard** as an
  explicit `--system` override (replacing the preset prompt): "execute
  directly, do NOT output another plan" — the model stops delegating.
  This is the soft recursion limit (default 8 levels of plans).
- `resume_session` re-applies the persisted spawn args, so the decision is
  made once at creation and survives restarts.

**Auto-run (sub-plans only)** — the top-level plan is the single user
gate: it waits for the Run button. A sub-plan (`depth > 1`) starts
running immediately after its window is created (`PlanAutoRunStart` →
same `startRunIn` path as the Run button) — the parent node is
WaitingForPlan and the R-series design is model-autonomous recursion.

---

## 7. UI Design

### 7.1 Plan Window (independent window, like a session window)

**P37 redesign principle: the DAG IS the window.** The plan window shows one
thing — the dependency graph. Everything textual (goal, task prompts, run
log, saved path) is hidden by default and lives in a floating info window
opened by the title-bar "?" button. Nothing that belongs to another layer
(concurrency override, export, editing) lives here.

#### Window chrome (2 elements)
- Each opened plan is an **independent draggable/resizable window** (reusing the session window panel/drag/resize/z-order machinery), not an overlay; multiple plans can be open at once;
- Title bar (unchanged height, single line): `Plan — <name>` + run-status dot + close ✕ + **"?" info button** (opens the floating description window below). No goal/meta text, no badge row, no controls inside the bar;
- **The system menu (⚙) lists all open plan windows** (name + run status); clicking raises/activates one. **No Plans manager entry (P30)** — a plan is reopened through its session's `[Plan: …]` status-bar link (PlanStatusOpen → openPlanFile from planMetas origin), which survives restarts;

#### Body: DAG canvas only (the core)
- The canvas **fills the whole window body** — no header block, no saved-path line, no run log, no export row, no detail panel. It pans/scrolls with the window, and the node colors ARE the run state (no separate status area);
- HTML/CSS DAG; rounded-rect node cards, colors by status (gray=ready, blue=running, green=succeeded, red=failed, orange=retrying, dashed=blocked/canceled);
- Node cards stay minimal: `title` + status icon by default; the retry badge `xN`, preset badge and tools line render **only when non-default** (attempts > 0 / preset ≠ default / tools present); hover shows the latest failure reason;
- **Run controls** = one compact semi-transparent strip **overlaid on the canvas top-right** (absolute, consumes no layout height). It renders only the buttons valid for the current run state — **Run / Pause / Resume / Stop / Load run**. Retry lives on the node (info window, below), not in the strip;
- **Wheel inside a window scrolls it natively** (DAG canvas / info window / messages); canvas zoom is wheel-only over the **empty background** — working inside a window never triggers an accidental zoom (P37);

#### Floating info window ("?" button) — all text lives here
- A small floating panel **anchored top-right inside the plan window** (v1: not draggable — it lives within the window and scrolls internally; drag deferred), **one per plan window**, opened by the title-bar "?" and by node clicks; its content follows the last action and it closes independently of the plan window:
  - **Plan tab** (opened by "?"): plan name, goal, the full task list (id / title / prompt / depends_on / preset / max_attempts), the run-log stream (node start / success / failure / retry events), and the saved path;
  - **Node tab** (opened by clicking a node that has NO session): that node's prompt, dependencies, failure history, output, attempt sessions, and the **Retry** button;
- Clicking a node WITH a session keeps opening the session (binding below) — never a panel;
- **Clicking a node (node ↔ session binding)**:
  - node has sessionId (succeeded nodes keep the binding; run.json persists `session_id`):
    - session window still alive → `ActivateSession` raises and focuses it;
    - session closed / after restart → **automatically `resume_session` from disk** (full history restored, title shows the `[Plan · planId/nodeId]` binding marker); restore failure is reported as a transient banner over the canvas (and in the floating info window's Plan tab);
  - node has no sessionId but has `lastSessionId` (Failed/Blocked/Canceled: session was closed by the runner) → **likewise auto `resume_session`** — failed/stopped node sessions are no longer lost, history can be reviewed anytime;
  - neither → the floating info window opens on the **Node tab** (full prompt, dependencies, failure history, output, attempt sessions, Retry);
  - **resume id semantics (P18 fix)**: `resume_session` issues a **new UUID** each time but **reuses the original on-disk dir**; the node **always stays bound to the original id (the dir name)**; `planResumedFrom` (live id → original id) records the mapping for the current session:
    - clicking the node while the session is alive → `findResumedLive` finds the live window and focuses it;
    - clicking again after closing → `resume_session` the original id again (the dir is still on disk), can open/close repeatedly with no "Session directory not found";
    - run.json always persists the original id → restorable after app restart;
    - `CloseSession` / `findPlanIdBySession` use `planResumedFrom` to attribute a closed live window back to its plan node (disconnect → node failure retry unchanged);
- **Opening a plan window auto-restores bindings**: opening a plan file silently reads `<plan>.run.json` (best-effort) and restores node states and sessionIds — afterwards clicking any already-run node reopens its session; **Load run** goes further and continues executing unfinished tasks;
- **Connection chain (P36 — deep node sessions show their whole path)**: replacing the single P19 curve, focusing a session that belongs to a plan node (or activating a plan window) draws the **FULL ancestor chain** — every segment from that window up through each ancestor plan↔session pair to the **top-level session**, so the lines lead directly to the topmost session window:
  - **chain shape** (built in `App/NodeConnection.elm`, `chainForSession`/`chainForPlan`, pure + unit-tested): the focused session's own node segment, then for each ancestor plan its plan↔owning-session segment, then (if that owning session is itself a node session) its node segment, etc. — alternating node/plan segments until a plain session is reached;
  - **all windows on the path are raised** (`raiseChainWindows`), stacked top→bottom: focused session, its plan (second layer, session z = plan z + 1), that plan's owning session, then *its* plan, … up to the top-level session — every curve is visible, nothing buried;
  - **transport.js draws one bezier per segment** (a fixed SVG overlay per segment on `<body>`; rAF measures DOM `getBoundingClientRect` every frame; follows drag/resize/scroll). Node segments run from the midpoint of the session window edge nearest the node to the node card center, z-index = the plan window's value (above the plan, below the session); plan segments run from the plan window edge nearest the session to the session's **`[Plan: <planId>]` button** when visible (else the session edge), z-index = the top of the two participants;
  - **resumed sessions** resolve through P18's `planResumedFrom` (fresh id → original dir id) both for the focused session and for every ancestor origin (`liveSessionForOrigin`); node ids may contain `/`;
  - the chain **stops at the deepest drawable level** when an ancestor owning session/plan window is closed (transport.js hides segments whose participants are missing) and terminates safely on meta cycles;
  - **no extra node↔node curves (P32, user clarification)**: the DAG canvas already draws the dependency edges between node cards — the chain only adds session↔node and plan↔session curves;
  - disappearance: focusing a plain session / closing or deleting a session or plan window on the path (the anchor session closing clears the whole chain); JS hides a node segment automatically when the node scrolls out of the visible canvas;
  - both curve styles share the **solid, thicker style** (`stroke-width: 3`, no dasharray) and an **S-shaped cubic bezier** (`curvePath` in transport.js — two independent control points offset on **opposite sides** of the travel line, so the curve arcs one way then back across the midpoint; `bow = clamp(20, 80, dist × 0.18)`);
#### Concurrency — fixed 8, not configured here (P37)
- The header concurrency input is **removed** (`concurrencyInput` / `parseConcurrency` deleted). Effective concurrency is the constant `8` (`defaultConcurrency`) for every run;
- **Future seam (v2, dynamic)**: `effectiveConcurrency` will be computed at run start from a system-load sample — the backend exposes loadavg via a lightweight RPC (next to `probe`), and a pure `Plan.Concurrency.choose : LoadSample -> Int` maps load → 1..8 (e.g. load < 0.5×cores → 8, load > 2×cores → 2, linear between), unit-tested. Mid-run adjustment is out of scope for v1 — the runner's scheduling invariants assume a fixed cap;

#### Export — removed (P37)
- The **Export JSON** row is gone (`PlanSetExportPath` / `PlanExport` / `exportPath` / `viewPlanExport` deleted). Plans are saved automatically at `sessions/<origin>/plans/<planId>/<planId>.json` on creation; the file on disk is the editable source of truth (the in-app view stays read-only);

#### Run semantics (unchanged)
- **Stop semantics (P23)**: clicking Stop = stop **all in-progress node sessions owned by this plan run** — the runner marks running/starting nodes Canceled, `closeAndClear` issues `CloseSessionFor` for every node with a bound session → **kills the alayacore process and closes the session window at once** (history stays on disk; clicking the node recovers it). **Not stopped**: succeeded nodes' sessions (kept viewable), other plans' sessions, normal sessions, planner sessions;
- **Cascade close (P34)**: closing a session window (✕) also closes everything it owns, recursively — every plan whose meta origin is that session is **stopped first** (StopRun → nodes Canceled → their node sessions' windows + processes closed, no respawn) and its plan window is closed; a node session's own sub-plans cascade the same way (through the same CloseSession path). `DeleteSession` in the Session Manager cascades too (the on-disk dir contains the whole `plans/` subtree anyway). Closing a node session MANUALLY still fails its node → retry (unchanged);
- **Plan window close cascades down too (P35)**: clicking ✕ on a plan window closes **every node session window bound to its nodes — under ANY run status**. If the run is still InProgress/Paused it is stopped first (StopRun → CloseSessionFor, so nothing respawns); terminal runs (Completed/FailedRun/Stopped) are NOT re-stopped (that would overwrite the status-bar status, e.g. Completed → Stopped), but any node session windows still open — e.g. sessions **resumed from disk under a Stopped/FailedRun plan for review** — are closed directly (`nodeSessionIdsForPlan` = live windows in `planNodeSessions`/`planResumedFrom`); their sub-plans cascade through CloseSession;
- Manually closing a NODE session window (while its plan is running) injects a disconnect event into the runner → the node fails and retries (unchanged); history stays on disk via run.json / session.alaya.

### 7.2 Plans Manager — REMOVED (P30)

> The standalone Plans manager overlay was removed: plans always belong
> to a session and are reopened through the session's `[Plan: …]`
> status-bar link (PlanStatusOpen). The global menu no longer has a
> **Plans** entry; plan deletion UI is gone (delete the plan file under
> `sessions/<origin>/plans/<planId>/` manually if needed). The open-plan
> window list in the system menu (window switching) remains.

### 7.3 Runner Sessions
- Plain session windows (clickable/viewable) with a `[Plan]` prefix in the title;
- Create args: `toolConfirm="allow"` (auto-approve tools, avoids confirmation-modal stalls), `preset`, `builtinTools` (node-level override).

### 7.4 Re-run Cascade — truncate, propagate, confirm (P38)

**Problem**: re-running a plan that already inserted its `[Plan Result]`
(+ trailing `[Plan: <planId>]` link) into its parent session currently
APPENDS the new result at the end of the parent's chat — breaking the
causal chain (old result → parent's continuation → new result) and, for a
sub-plan, the parent node is already `Succeeded` so the feedback never
wakes it (`resumeDelegatedNode` only acts on `WaitingForPlan`).

**Design: replace semantics, gated per level, confirmed up front.**

#### 7.4.1 Trigger & scope computation (pure, unit-tested)

- A "re-run" is a `Run` click on a plan that already has an insertion
  point in its origin session — the **last** parent message starting with
  `[Plan Result]` and containing `[Plan: <planId>]` (multiple past runs
  exist → truncate from the latest; earlier runs stay as history).
- First run (no insertion point) → current behavior, no confirmation.
- `impactScope : Model -> String -> ImpactScope` walks the ancestry from
  the re-run plan upward via `meta.origin` → `findPlanIdBySession`:
  - every ancestor plan + the affected branch (the delegated node and its
    **transitive downstream** — `{{tX.output}}` dependents);
  - every session that will be truncated (each level's node session);
  - sub-plans created inside the truncated region (their windows must be
    closed, their feedback suppressed);
  - per-session user-message count after the insertion point (shown in
    the confirmation);
  - terminates at the top-level plan (origin = plain session) or on a
    **visited set** (cycle safety — NOT recursion_limit: upward walks an
    existing fixed hierarchy, bounded by construction; the limit only
    governs downward delegation).

#### 7.4.2 Confirmation UI (before anything is truncated)

- When `impactScope` is non-empty, `Run` opens a confirmation dialog
  instead of starting: title "Re-run affects N plans", a chain readout
  `A (re-run) → B (partial: t2,t3,t4) → C (partial: t4) → top session`,
  per-level truncation warnings including **user messages that will be
  removed** ("B's t2 session: 3 of your messages after the old result
  will be truncated"), and the list of child plans to close.
- **Confirm** = one-time authorization for the whole chain (no per-level
  dialogs; a `cascadeConfirm` flag suppresses re-prompts while the chain
  runs). **Cancel** = nothing happens.
- Optional v2 affordance: "re-run only to direct parent" vs "all
  ancestors" (default all).

#### 7.4.3 Execution per level (sequential, asynchronous)

1. Truncate the level's parent session at the insertion point (in memory
   + persist to session.alaya immediately — a later resume must not
   resurrect the old messages); close child plans spawned in the cut
   region.
2. Reset the delegated node `Succeeded → WaitingForPlan` (at re-run
   start, not at feedback), parent run `Completed → InProgress`.
3. On plan completion, truncate + re-insert the new `[Plan Result]` into
   its parent, then `ResumeDelegatedNode` (node → Running) as today.
4. Node answers → if its output changed → **partial re-run** of the
   parent plan (`ResumeBranchFrom nodeId`: reset the node + transitive
   downstream to Pending; parallel independent branches keep results)
   → plan completes again.
5. **Upward gate**: only if the plan's result summary changed does the
   cascade continue to the next level. Terminators: top-level plain
   session / output unchanged / user-input guard (already authorized by
   the confirmation) / failure or Stop of a level (chain stops, state
   recoverable: upper nodes stay WaitingForPlan) / visited set.

#### 7.4.4 Implementation notes (P38, done)

- **Ancestry is persisted**: `meta.json` gains `parent_plan_id`
  (computed once at creation from the parent run's binding; old meta
  files decode leniently to Nothing). `Plan/Cascade.elm` walks the
  ancestry from the meta index alone — closed ancestor windows
  (auto-closed on completion, D11) still participate.
- **Closed ancestors are reopened on confirm**: their runs are needed to
  capture old summaries and resume nodes. `planCascadeOpenQueue` opens
  them one by one (openPlanFile → silent run.json restore); the root run
  starts when the queue drains (`openNextOrStart`). The walk stops at the
  first CLOSED session on the path (no feedback/truncation possible —
  D7 record-only semantics preserved).
- **Gate**: at confirm, each level's old summary is captured
  (`buildCascadeState`); on completion, an unchanged summary makes the
  cascade a silent no-op (nothing truncated, nothing fed back, ancestors
  untouched — nodes are only reset at feedback time, gated).
- **Reset restores the binding**: completion clears a node's `sessionId`
  (closeAndClear keeps `lastSessionId`); the `Succeeded →
  WaitingForPlan` reset re-attaches `sessionId = lastSessionId` so
  `ResumeDelegatedNode` / `TaskDone` routing still finds the node.
- **Child plans in truncated regions**: closed via the P35 cascade and
  their feedback suppressed (`planSuppressFeedback`) — a completion
  inside a rewound region never inserts anything.
- **Truncation is fork-based (P38)**: when the gate passes and the live
  origin session has a fork point (the message before the old `[Plan
  Result]` carries a history id), the cascade FORKS the parent session
  instead of truncating in memory. `fork_session` was extended (Rust +
  Go, symmetric) to accept the node-session attributes — `preset`,
  `builtinTools`, `toolConfirm`, `systemPrompt`, `workDir`, `planId`,
  `nodeId`, `originSessionId` — so the fork lands in the plan's nested
  node-session dir and keeps the node's config + preset system prompt. The
  fork's `session.alaya` is written by alayacore and REALLY contains
  only the truncated history → reopening the session after a restart
  shows the correct state. Adoption (`adoptCascadeFork`): rebind the
  node to the fork (`sessionId = forkId`, `Succeeded → WaitingForPlan`),
  rewrite the child plan's **`parentSessionId`** to the fork (persisted —
  `origin` is KEPT: it locates the plan's own dir, while the binding /
  feedback / cascade walk resolve through `parentSessionOf`), close the
  ORIGINAL session (safe after the rebind — its disconnect finds no
  node), send the new `[Plan Result]` to the fork, resume the node. The
  fork session is marked as a replay so its replayed plan messages do
  not auto-create duplicate windows.
- **No fallback — fork failure is an error (D9)**: the fork is the ONLY
  truncation mechanism. When it cannot be issued (origin session closed,
  session state unavailable, or the plan JSON message carries no history
  id) or the backend fork fails, the cascade ends with a `CascadeError`
  shown on the plan window's error banner, the window stays open, and
  NOTHING is truncated or inserted. There is deliberately NO in-memory
  truncation fallback: a truncation that is not written to session.alaya
  would resurrect the old history after a restart, putting the new
  result at the END of the conversation past later plans (the exact bug
  the creation anchor fixes). The completed run + its feedback remain in
  run.json / meta.json, so a re-run after fixing the cause works.
- **v1 edge**: `WaitingForPlan` successors inside a re-run branch are
  left alone (their own sub-plan feedback resumes them; that answer may
  still reflect pre-cascade context).

---

## 8. Backend & Port Changes (minimal, dual-backend parity)

### 8.1 File Read/Write Commands (P1)

| New command | Rust | Go | transport.js | Ports.elm |
|---|---|---|---|---|
| `fs_write_file_text {path, content, createParents}` | `commands/fs.rs` | `handlers/fs.go` | new port | `fsWriteFileText` + `onFsWriteResult` |
| `fs_read_file_text {path}` | `commands/fs.rs` | `handlers/fs.go` | new port | `fsReadFileText` + `onFsReadResult` |

- Error messages: `Cannot write file: ...` / `Cannot read file: ...` (aligned with existing style);
- `createParents=true` auto-creates parent dirs (first save of the plans dir);
- Path policy reuses existing fs commands (no absolute-path restrictions; plan files are written under the session's plans dir);
- Tauri capabilities unchanged (custom commands don't go through the permission system);
- Registered in `generate_handler!` / the RPC dispatcher; `docs/go-backend.md` command map updated in sync.

### 8.2 Built-in Tool Set = a second tool_confirm (symmetric design, constraints C1/C4)

| Layer | Change |
|---|---|
| `src-tauri/src/alayacore.rs` `spawn()` | add a `builtin_tools: &str` argument; append `--builtin-tools=<list>` when non-empty (alongside `--tool-confirm`; **empty = not passed = alayacore default all tools**) |
| `src-go/internal/core/core.go` `Spawn` | same as above |
| `commands/settings.rs` + `handlers/settings.go` | `GlobalSettings` gains a `builtin_tools` field; get/sync support read/write; normalization reuses `normalize_tool_confirm` (trim/dedup/reject spaces) |
| `commands/sessions.rs` + `handlers/sessions.go` | `create_session` gains an optional `builtinTools` argument (explicit override; default = the session's preset settings.conf builtin_tools) — fully symmetric with the existing `toolConfirm` logic |
| `commands/sessions.rs` + `handlers/sessions.go` | `create_session` takes a REQUIRED `preset` argument (no active preset): internally copies **the given preset** into `session_dir/config` (reusing `dirs::copy_dir_excluding`, excluding settings.conf). **Must not pass the preset path directly as configPath** (breaks resume_session) |
| `transport.js` + `Ports.elm` | `createSession` port carries `toolConfirm` / `preset` / `builtinTools` fields |
| `Overlay/Settings.elm` | add a "Built-in tools" input (alongside Tool confirm) and a "System prompt" textarea, configurable per preset |
| Tests | Rust unit tests + Go unit tests + error-message parity assertions |

**Flag semantics note**: alayacore `--builtin-tools` unspecified = all tools; explicit empty string = no built-in tools (MCP-only). v1 supports only two states: **empty = all, non-empty list = subset**; MCP-only is an edge case — if needed, discuss a `"none"` special value.

### 8.3 Graceful Close (close_session, P12 evolution → P25 cancel-first)

**Problem**: the original `close_session` SIGKILLed the child directly. alayacore
only writes the full session to `session.alaya` in `handleTaskDone` (task end)
and on the `:save` command, and the rawio adapter has **no** SIGINT handler —
so closing a window = discarding the in-flight turn (same when the app is
killed). C1 forbids modifying alayacore, so we can only control **what we send /
how long we wait** (alayacore's exit paths were verified read-only).

**Verified alayacore facts** (re-verified against v0.83.0 / message_version 12):
- `save` CI command with empty args = save to the `--session` file (`session.alaya`);
- `cancel` CI command = cancel the current task (`activeTask.cancel()` via the per-task context) → the task goes through `taskResultCh` → `handleTaskDone` **auto-saves** up to the cancel point; with no task it returns `STATE_NOTHING_TO_CANCEL`;
- stdin EOF ends the session: `drainUntilTaskDone()` **no longer exists** (removed in alayacore's prompt-deferral work), so EOF now means "no more prompts" and `run()` returns once nothing is in flight — it does not run a task to completion;
- rawio has no SIGINT handling (only plainio/terseio do);
- **EOF is no longer the only graceful exit signal**: the `quit` CI command (alias `q`) ends the session from inside it, and the session's last act on stdout is `SM {"type":"session","data":{"state":"closed"}}`, after which nothing follows. AlayaFace does not send `quit` — its close is cancel-first and `quit`'s "let the task finish" semantics are the opposite — but the terminal frame is what both readers now end a session on (§8.8).

**AlayaFace-side implementation (dual-backend symmetric, P25: cancel-first, no backward compat)**:

```
close_session:
  1. send CI "cancel" (best-effort, fire-and-forget: cancels the current task →
     alayacore saves up to the cancel point; errors ignored if no task/process dead)
  2. send CI "save" (best-effort, disk-write fallback)
  3. close stdin → EOF (task already canceled → exits immediately, no drain-to-complete)
  4. wait ≤ 5s for natural exit (GRACEFUL_CLOSE_TIMEOUT)
  5. still alive → SIGKILL fallback
```

- **Why cancel-first**: Stop / closing a session window means "stop now", not
  "wait for the task to finish". P12's drain semantics (run the current task to
  completion after EOF) let a Running node keep executing up to task end after
  Stop (user-tested: Stop couldn't stop all nodes). The cancel command is
  natively supported by alayacore (C1-safe): the task is canceled →
  `handleTaskDone` auto-saves → history is kept up to the cancel point (loses
  less than SIGKILL, waits less than drain). All close_session calls are
  cancel-first with no compat argument (user explicitly required "no backward
  compatibility");
- `kill_child` / `KillChild` (Drop / disconnect path) keeps **EOF grace 3s
  then kill**: that path only has the child handle (no stdin pipe), so it can't
  send CI cancel; when stdout disconnects the child has usually exited, so it
  returns immediately;
- Rust side `SessionHandle.stdin` becomes `Arc<tokio::sync::Mutex<Option<ChildStdin>>>`:
  graceful close sets the slot to `None`, i.e. closes the pipe (not dependent on
  Arc refcount); writers (send_prompt / send_raw) return "Session is
  disconnected" for `None`; synchronous contexts use `try_lock`
  (spawn_blocking / Drop);
- Go side `closeGracefully` does **not call `cmd.Wait()` itself** — reaping is
  uniformly handled by the reader disconnect path's `killOnce → KillChild`
  (`os/exec` forbids concurrent Wait; the race detector flagged it in testing);
  it only polls `Connected()` until stdout EOF (= child exited naturally) or
  timeout, then `kill()`;
- fakecore hang mode: hang-once no longer `sleep`s and blocks the main loop —
  while hung it keeps reading stdin, swallows UE, and answers CI `cancel`
  (task-done frame + CO), simulating alayacore's "task stuck but command loop
  alive" (real alayacore's cancel goes through cancelReqCh, independent of the
  input pipe);
- Tests: Rust (cancel frame reaches child stdin before save / stubborn child
  killed on timeout / kill_child grace / dead child no panic); Go integration
  (fakecore `save` writes a session.alaya marker → after close the file contains
  the saved marker; new `TestIntegrationCloseCancelsHungTask`: hung task exits
  <3s after close, proving cancel interrupts the hang instead of waiting out
  the grace SIGKILL); E2E (after Stop, the hung t3 session closes immediately).

**Known limitation**: if the cancellation itself gets stuck (extreme), the 5s
grace + SIGKILL still backstop it — but the `save` frame has already flushed, so
at least everything before the task start survives; "resume an unkillable
process" stays v2 (resume the child).

### 8.4 Directory Isolation (per-plan working directory, P16)

**Problem**: all alayacore child processes share cwd = the backend process's
startup dir. Parallel nodes clobber each other's files, plans pollute each
other, and the backend cwd gets written into.

**Solution**: **per-plan working directory**
`sessions/<originSessionId>/plans/<planId>/work/` — all node sessions of
one plan share it (file-passing mode still works: t1 writes a file, t4
can read it), plans can't see each other's files, and the backend cwd
stays clean. Normal sessions / fork / probe don't pass it (keep the
backend cwd, backward compatible).

- `create_session` / `resume_session` gain an optional `workDir`: non-empty → backend `MkdirAll` + spawn with child cwd (Rust `Command::current_dir` / Go `cmd.Dir` — **pure AlayaFace-side change, C1-safe**, alayacore is unaware);
- Plan Mode node sessions derive `planWorkDir planId model` in Elm (from the planMetas origin) and pass it on both create and resume;
- Tests: Go integration (create/resume with workDir → fakecore boot frame reports `cwd`, asserted to match; without → backend cwd) + Rust mechanism-level (current_dir applies) + E2E (after Run, assert `plans/<planId>/work` exists).

### 8.5 Task Timeout (P16 — REMOVED in R1)

**Status: removed.** The R-series refactor (R1) deleted task timeouts
entirely: the `default_timeout_seconds` / `timeout_seconds` schema fields,
the `Time.every` tick subscription, and the `Tick` event are gone. Nodes
have no timeout — a hung task stays Running until the user Stops it
(cancel-first close, §8.3) or the session disconnects. Hung nodes are an
accepted experience-period limitation (see docs/archive/REFACTOR.md §8).

Historical design (for reference, no longer implemented): `Time.every
1000ms` → `PlanTick` → `Tick now` → `failNode "Timeout after Ns"` for
`Starting/Running` nodes past their limit, with the failure path reused
(close + auto-retry / Failed + downstream Blocked).

### 8.6 Output Injection (`{{tX.output}}`, P24)

**Problem**: downstream tasks often need upstream outputs (e.g. "write the
report based on t1's research"). v1 prompts are self-contained → the
downstream model can only re-search or make things up (real-model run testing:
t4 needed t1/t2/t3 results but couldn't get them).

**Solution**: `tasks[].prompt` supports the template `{{<taskId>.output}}`,
replaced at runtime with that task's **final answer at completion** (the last
non-empty assistant text in the session):

- **Recording**: at TaskDone (SM task-end frame), the Update layer extracts the
  last assistant text from the session's message history (frames are ordered:
  AT arrives before the SM task-done frame) → carried as `R.TaskDone sid
  isError output` → the runner writes `NodeRunState.output` on success; not
  recorded on failure/retry;
- **Injection timing**: a node is only scheduled (Starting) after all
  dependencies Succeeded, and bindSession resolves the template when generating
  `SendPrompt` — upstream outputs are guaranteed to exist by then; template
  replacement is the pure function `Plan.Inject.injectOutputs` (find
  `.output}}` after `{{`, exact match no spaces; unknown id / no output →
  replaced with a placeholder notice, **the raw template is never
  leaked to the model**; `{{` without `.output}}` is kept verbatim);
- **Persistence**: `output` is written to run.json (§10) → after restart /
  silent restore, downstream nodes can still inject when starting (upstream
  Succeeded nodes don't rerun; output must survive restarts); re-Run
  (StartRun) clears all outputs (a fresh round);
- **UI**: the node detail panel shows Output (placeholder when none);
- **Planner teaching**: each preset's `system_prompt` (settings.conf,
  resolved to `--system` at session creation) tells the model: when a
  downstream task needs upstream output, reference it with `{{t1.output}}`
  (only for tasks already declared as dependencies);
- Tests: `PlanInjectTest` (10 cases: replace/missing/unknown/keep-verbatim) +
  runner (success records, failure doesn't, downstream SendPrompt injects,
  missing → placeholder, re-Run clears) + codec roundtrip + E2E (fixture t2
  prompt references `{{t1.output}}`; fakecore echoes the received prompt →
  assert t2's session contains t1's output text and no raw template).

### 8.7 Session Directory Hierarchy & Plan Ownership (P27→P28)

**Problem**: every session (plain chats AND plan node sessions) lived
flat in `~/.alayaface/sessions/<uuid>/`, and plan documents lived in a
separate top-level `plans/` root. Plan child sessions were
indistinguishable from plain sessions on disk, and plans appeared
independent of the session that created them (P27 nested the node
sessions under plan-keyed subtrees, but kept plan FILES in `plans/`).

**P28 decision (user)**: a plan is not an independently importable
artifact — it always comes FROM a session. So **every plan lives inside
the session that created it**, and the plan "import" feature (Browse tab
+ related UI/logic) was **removed**:

```
~/.alayaface/sessions/
  <uuid>/                  ← PLAIN sessions ONLY (top level = never a plan child)
    session.alaya / config/
    plans/                 ← plans created by this session (0..N)
      <planId>/            ← one subtree per plan (sanitized id)
        <planId>.json      ← plan document
        <planId>.meta.json ← runtime metadata (origin = THIS session, on-disk id)
        <planId>.run.json  ← run state
        work/              ← per-plan working directory
        <nodeId>/          ← one subtree per plan node (sanitized id)
          <uuid>/          ← the node's session dir (config/ + session.alaya)
```

There is **no top-level `plans/` root** anymore.

- **create_session** / **resume_session** / **delete_session_dir** gain
  optional `originSessionId` + `planId` + `nodeId` arguments (the
  frontend passes all three for node sessions, none for plain sessions):
  - `create_session` with planId → `sessions/<originSessionId>/plans/<planId>/<nodeId>/<uuid>/`;
    without → `sessions/<uuid>/` (unchanged);
  - `resume_session` with planId resolves directly to
    `sessions/<originSessionId>/plans/<planId>/<nodeId>/<sessionId>`
    (the resumed session keeps its fresh-id semantics and the ORIGINAL
    on-disk dir, P18); plain sessions (no planId) resolve at the top
    level. **No legacy layouts are supported** (user: no migration —
    old-layout sessions are simply not resumable);
  - `delete_session_dir` uses the same resolution;
- **Plan file paths** (frontend): `planDirOf` / `planFilePathOf` derive
  them from `planMetas[planId].origin.sessionId` — the **on-disk** origin
  id (PlanSaveReady resolves a fresh resume id back through
  `planResumedFrom` first, so a plan created from a RESUMED session still
  lands under the real session dir); the Plans manager lists plans from
  the planMetas index (no directory scan), and the meta.json index
  rebuild is a two-level scan: `sessions/` → each session's `plans/` →
  every `*.meta.json` (`planMetaDirQueue` / `planMetaDirListing`);
- **Sanitization**: origin/plan/node ids may contain `/`, spaces, etc.
  (node ids may contain `/` by schema) → `SanitizeDirComponent` /
  `sanitize_dir_component` map every char outside `[A-Za-z0-9_-]` to `_`
  (including `.`, so an id of `..` can never escape the sessions dir),
  empty → `p`. **Deterministic**: create and resume apply the same
  mapping, so both sides always agree;
- **list_session_dirs** (Session Manager) lists ONLY top-level dirs that
  directly contain `session.alaya` — plan subtrees never appear, and a
  listed entry is by construction not a plan child session;
- **Removed**: the Plans manager Browse tab (file-picker import),
  `PlanManagerTab`, `PlanManagerBrowser*` / `PlanManagerSwitchTab`
  messages, `planBrowserPick`, and the plan-manager `fs_list_dir` usage;
- **UI binding**: meta.json origin records the session's on-disk id;
  status-bar / feedback / replay-guard lookups resolve a rendered
  (possibly resumed) live id back to the on-disk id
  (`planMetaForMessage`, `messageBoundToPlan`, `feedbackCompletedPlan` →
  `NC.liveSessionForOrigin`), so the binding survives resume/restart;
- Dual-backend parity: Go (`internal/dirs`, `handlers/sessions.go`) and
  Rust (`src-tauri/src/dirs.rs`, `commands/sessions.rs`) implement the
  same layout and sanitizer;
- Tests: Go `TestSanitizeDirComponent` / `TestCreatePlanSessionDirFromNests` /
  `TestIntegrationNestedPlanSessionDir` (create→nested under the origin,
  manager hides plan dirs, nested resume works, resume without
  origin/planId fails, nested delete) + Rust
  `sanitize_dir_component_maps_to_safe_names` /
  `create_session_dir_nested_keeps_plan_children_out_of_top_level` + E2E
  (asserts `sessions/<origin>/plans/<planId>/{t1,t2,t3}/<uuid>`, plan
  document/meta/run inside the session dir, no Browse/import tab).

---

### 8.8 How a Session Ends (protocol v12)

Three things the adapter used to guess, and no longer has to. All are
dual-backend symmetric (`reader.rs` / `session/reader.go`), and
`scripts/check-alayacore-protocol.sh` is what keeps the wire facts from going
stale (§8.9).

**The terminal frame.** Since message_version 12 the session's last act on
stdout is `SM {"type":"session","data":{"state":"closed"}}` — sent exactly once,
after every other frame, with nothing after it. Both readers recognise it and
announce the session's end from it, because EOF is a worse source of that fact
than it looks: stdout stays open while *anyone* holds the write end, so a
grandchild of alayacore inheriting the pipe keeps a finished session looking
live to the reader, and therefore to the window.

**Exactly one end announcement per session.** The client's plan runner fails its
node on every `core-status connected:false` it receives, so the frame and the
EOF that follows it describe one death and must produce one event. The reader
keeps an `announced` flag for that; the EOF still reaps the child (the only
thing it can still decide by itself). `TestIntegrationSessionEndsOnTheTerminalFrame`
holds the whole chain — real subprocess, WebSocket client, one event, its
wording — and was mutation-checked both ways.

**What the reader does NOT do on the frame:** clear its own `connected` flag, or
reap. That flag means "the pipe is usable", and EOF is what decides that;
`close_session` waits on the child actually exiting (Rust `try_wait`, Go
`Connected()`), and moving that moment earlier on one side only would be the
nominal-vs-behavioural drift recorded as B2. The wording is the visible
difference: "Session closed by alayacore" (the core finished) versus
"Connection closed" (the pipe went away, and the reason may be on stderr).

**The stderr tail.** alayacore puts every failure it cannot send as a frame on
stderr, because the wire only exists once a session has started — a session file whose
`message_version` it will not load, an unusable config, a tool it could not exec.
Those abort startup before the first frame, so the reader used to observe stdout
EOF and report "Connection closed" as the whole story; with a packaged desktop
app there is no terminal behind the process, so the reason was written nowhere the
user could find. `spawn` now pipes stderr, drains it through the backend's own
log (nothing that used to be visible is lost) into a bounded `StderrTail`, and the
reader quotes its last line:

```
Connection closed: Error: failed to load session: session file version
mismatch: got 14, expected 15
```

That message is the price of a version bump being user-visible: session files
carry `message_version` and alayacore's loader demands an exact match, so every
bump makes the user's existing sessions unloadable until they are edited or
rewritten by a run of the matching core. AlayaFace neither migrates nor edits
them (it is not our file to rewrite); it reports why they failed.

**The one case refused before spawning.** `resume_session` reads that
frontmatter key (`session_file_message_version` /
`core.SessionFileMessageVersion`, over a 4 KiB header window) and refuses a file
whose recorded version differs from the pin. AlayaFace ships pinned to a specific
alayacore, so the pin IS that core's number, and the refusal is not a second copy
of the load rule — it is the same rule applied where the user still has the
context: the Session Manager row they clicked, or the plan window that asked for
the node. Without it they get a window that opens, dies, and then answers every
retry with "Session is already active", because the entry was registered.

Three things the check must get right, and each is tested: **unknown is not
incompatible** (a file with no frontmatter — which is what fakecore writes, so
every e2e that resumes one leans on this — goes through to the core, as does an
unreadable file or a non-numeric value); a matching version goes through (it is a
version test, not a ban on reading files); and the refusal registers nothing, so
repeating it gives the same sentence. Read, compare and message live together in
one function per backend (`session_file_rejection` / `core.SessionFileRejection`)
so a test covers the DECISION rather than the parsing: flipping `!=` to `==`
would refuse every session on disk, and only that test says so.

Everything else remains the core's call, which is what the stderr tail is for. A
bad config, a corrupt file and a tool the core cannot exec abort the same way —
before any frame exists — and none of them can be pre-checked.

The client finishes the chain: `core-status.message` is turned into one
transcript line (`Session.Handlers.appendEndNotice`, applied by
`Session/Events.elm statusEvent` on a disconnect only). Not into a status strip —
7c99f83 dropped the title-bar status line, which is why `statusMsg` has no
reader and why writing it was not the same as telling the user. The append is
idempotent on the text, because a buffered status event can reach a session that
already announced its own end. `e2e/end-reason-e2e.mjs` covers the whole chain in
a browser: a core that dies at startup with a stderr reason (the transcript must
carry that reason), a live core killed under a window (no stderr, so the plain
text), and one death never producing two lines.

**`quit` is not used.** The v12 `quit`/`q` CI command ends the session *after
letting a task in flight finish* — the opposite of close_session's cancel-first
policy (§8.3), which exists because Stop means stop. It is documented here so the
absence reads as a decision, and `CE` (input end) is carried in both tag
alphabets for the same reason: this adapter has no end-of-prompts to declare and
closes stdin outright when it wants the process gone.

### 8.9 Keeping the wire facts current

`make check-protocol` (`scripts/check-alayacore-protocol.sh`) compares the eight
things AlayaFace duplicates from AlayaCore — `message-version`, the frame tag
alphabet, the session states the core broadcasts, the command names we send, the
content kinds a user message may carry (the vocabulary `model.conf`'s
`input-modalities` draws from), the wire protocols `model.conf`'s
`protocol-type` takes (the vocabulary `validateModel` checks it against), the
built-in tool names `Session.ToolView` renders per tool, and the argument keys
each of those tools declares — against the core when it is checked out next door
(and refreshes `testdata/alayacore-*.txt`), against those fixtures otherwise. It
is the twin of
`make check-schema` for the protocol rather than the config, and it exists
because the v12 bump arrived and nothing noticed: the pin sat at 11, so the home
screen told users to *downgrade* their core while sessions went on running
against a format the adapter claimed not to know.

The last axis was added after v27, and its reason is the sharper one: v27 renamed
four tool-argument keys (`start-line`/`num-lines` → `start`/`count`,
`old-string`/`new-string` → `old`/`new`) and every axis above stayed green,
because `edit` was still `edit`. The pin went red and nothing else did — and a
pin says a format moved without saying where. The running symptom was not an
error: `editFileDecoder` failed on the renamed field, `editView` answered the
failure with its JSON fallback, and an edit rendered as raw JSON where a red/green
diff used to be. An axis that compares tool *names* stops at the door; this one
goes through it.


## 9. Presets & Seed Presets

- There is NO active preset: every session (user or plan node) is created
  under an EXPLICIT preset — the user picks one from the global menu's
  "New Session" hover submenu; plan nodes set `tasks[].preset` per task
  (the plan contract tells the model to always set it);
- seed presets (built into the repo, seeded on FIRST RUN only — the
  presets root is empty; deleting a seed never resurrects it):

| preset | role | settings.conf |
|---|---|---|
| `Simple` | light everyday chat + one-sentence subtasks | `system_prompt` = plan contract, Simple framing; empty tool lists |
| `Complex` | heavy reasoning / multi-step / research subtasks | `system_prompt` = plan contract, Complex framing; empty tool lists |

- Each preset's `system_prompt` (settings.conf) is resolved by the
  backend at session creation and passed as `--system`: the plan-mode
  contract (when to plan, the exact DAG JSON schema, per-task preset
  choice, `{{tX.output}}` rules, stop-and-wait). Both seeds carry the
  full contract — any session may be asked to create a plan;
- Seed presets are just structural templates (model/MCP placeholders);
  the user fills in api_key/connection strings and tunes settings.conf;
  the preset manager supports copy/rename/delete, so users can customize
  from a seed (the New Session submenu lists whatever presets exist,
  scrollable for large lists). The built-in seeds (Simple/Complex) can
  be copied but NOT renamed or deleted — the seeded plan contract
  references them by name.

---

## 10. Persistence

```
~/.alayaface/plans/
├── <planId>.json        ← normalized plan (user-editable source of truth; UI is read-only)
└── <planId>.run.json    ← run state (node states/attempts/failure records/sessionId map/timestamps)
```

- planId = name slug + timestamp (e.g. `monthly-report-1722864000000`);
- disk write on every state transition: terminal transitions always written, intermediate transitions throttled;
- node binding multi-field persistence: `session_id` (current active binding), `last_session_id` (the most recent session that ran the node, even if closed/failed, still `resume_session`-able for review), `attempt_session_ids` (**all** session ids ever bound to the node, deduped, kept across retries/runs), `output` (the node's final answer on success, for downstream `{{tX.output}}` injection) → node ↔ session bindings survive restarts; old attempt sessions are no longer lost when retries rebind (the node detail panel's "history sessions" list opens them directly); silently restored when opening a plan window; clicking a node reopens its session;
- **Resume (v1)**: reopen the app → open the plan → restore from run.json; unfinished/failed/blocked nodes **re-execute from scratch** (new sessions; no child-process resume; true checkpoint resume is v2);
- **Close-to-persist (cancel-first close, §8.3)**: close_session first sends CI `cancel` (cancels the current task → alayacore **auto-saves up to the cancel point** via handleTaskDone), then `save`, then closes stdin (EOF → task already canceled → exits immediately) → waits ≤5s for natural exit → SIGKILL fallback; the Drop/disconnect path goes through kill_child with a 3s EOF grace. Everything before the cancel point is preserved in full (loses less than SIGKILL, waits less than drain).

---

## 11. Test Plan

| Layer | Content |
|---|---|
| Elm unit tests | `Plan/Types`: decode success/failure, cycle detection, unknown dependency, duplicate ids, normalization, roundtrip; `Plan/Layout`: diamond/chain/parallel layering coordinates; `Plan/Runner`: concurrency cap, dependency gating, retry counting & FailureRecord appending, Stop/Pause/manual retry, disconnect & task_error handling; `Plan/Detect`: fenced extraction boundaries |
| Rust unit tests | fs_write/read roundtrip, createParents, error messages; settings builtin_tools normalization; create_session preset/builtinTools arguments |
| Go unit tests | same as above + error-message parity assertions against Rust |
| Integration | fakecore extensions: simulate task_error → runner retries → second attempt succeeds; end-to-end: Create Plan → save → Run → parallel windows → click node to open window |

---

## 12. Phased Implementation Plan (historical records in docs/archive/TODO.md)

| Phase | Content | Status |
|---|---|---|
| P0 | `Plan/Types` + `Plan/Detect` + all unit tests | ✅ done |
| P1 | `fs_write_file_text` / `fs_read_file_text` (Rust+Go+bridge+Ports) + unit tests | ✅ done |
| P2 | plan capture + auto-save plans dir + Plans manager (list/open/delete/import); R2: auto-create replaces the button | ✅ done |
| P3 | `Plan/Layout` + DAG view (HTML/CSS, not SVG) + node detail panel | ✅ done |
| P4 | `Plan/Runner` state machine + Run/Pause/Stop/Retry + failure retry & reason recording + run.json persistence + Resume | ✅ done |
| P4.5 | `create_session` gains `preset`/`builtinTools` arguments + settings.conf `builtin_tools` + seed preset seeding | ✅ done |
| P5 | polish (run log/docs/README etc.) | ✅ done |
| P6 | Plan Session (menu entry + `--system` planner instructions + `[Plan]` title) | ✅ done |
| P17–P23 | Plans manager Browse import / node-session resume dir id / node↔session connection curve / config empty shells / Plan Session role lock + no tools / Stop closes node windows (see docs/archive/TODO.md) | ✅ done |
| P24 | output injection `{{tX.output}}` (§8.6: TaskDone records output → run.json persistence → downstream SendPrompt replacement → detail panel display) | ✅ done |
| P25 | close_session cancel-first (§8.3: Stop/close window immediately cancels the task, history saved up to the cancel point) | ✅ done |
| P26 | plan JSON top-level `"type": "alayaface-plan"` marker (§5/§6.7: the button only recognizes the explicit marker; **required, no compat** — missing/wrong value errors out) | ✅ done |
| P27 | connection curves upgraded (§7.1: plan↔owning-session curve anchored to the visible `[Plan: …]` button; both curves solid + thicker with a 2-control-point bezier) + session dir hierarchy (§8.7: node sessions nested, top level = plain sessions only) | ✅ done |
| P28 | plans live INSIDE the session that created them (§8.7: `sessions/<origin>/plans/<planId>/` — document/meta/run/work/node sessions; no top-level `plans/` root); **import removed** (§7.2: single-view manager over the planMetas index, no Browse tab); meta origin = on-disk session id, bindings resolve live ids | ✅ done |
| P29 | removed all backward-compat code (§8.7: no session-dir fallback chain; Plan/Meta strict decode, origin non-Maybe; legacy config-seed heal removed; always-true `has_session_file` dropped) | ✅ done |
| P30 | system-menu **Plans** entry removed (§7.1/§7.2: the whole Plans manager overlay is gone — plans reopen via the session's `[Plan: …]` status-bar link; the open-plan-window switcher list stays) | ✅ done |
| P32 | user-driven UI/CI pass: **S-shaped bezier** (two control points on opposite sides) (§7.1); ~~ancestor-chain curves~~ **removed per user clarification** — the DAG already draws node↔node edges, so focusing a node session draws only the session→node curve (P19), and an active plan window connects only to its owning session's `[Plan: …]` button (P27); **overlay scrollbar** (native scrollbar hidden → messages stay exactly as wide as the prompt input; custom thumb floats over content, transport.js); **uniform Session Manager list buttons**; **no auto-created session at startup** (welcome screen, user opens sessions on demand) (§4); **GitHub CI extended** — Tauri `cargo build` + full E2E job (Go backend + fakecore + headless Chrome) | ✅ done |
| P33 | **page-refresh session reclaim** (user bug): a refresh orphans the backend's session handles (their windows died with the old page) → `resume_session` kept failing with "Session is already active" until the backend restarted. New `close_all_sessions` RPC (Rust+Go, graceful cancel-first close — history preserved) fired once on page load; restart-e2e gained a page-refresh phase | ✅ done |
| P34 | **cascade close** (user request): closing a session window also closes everything it owns, recursively — its plans (meta origin) are stopped (StopRun → no respawn), their node sessions closed, plan windows closed; sub-plans of node sessions cascade the same way; `DeleteSession` cascades too. Pure lookup `Plan.Meta.plansOwnedBySession`; plan-e2e gained a cascade step | ✅ done |
| P35 | **plan-window close cascades down** (user request): closing a plan window (✕) closes **every node session window bound to its nodes under ANY run status** — active runs (InProgress/Paused) are stopped first (no respawn); terminal runs are not re-stopped (status bar keeps Completed/FailedRun/Stopped) but their open node-session windows (e.g. resumed from disk under a Stopped plan) are closed directly via `nodeSessionIdsForPlan` (live windows in `planNodeSessions`/`planResumedFrom`); sub-plans cascade through CloseSession. plan-e2e gained 8e (Stopped plan + resumed t1 window → plan ✕ → t1 closes) + 8d | ✅ done |
| P36 | **connection chain** (user request — supersedes P32's "no ancestor-chain curves"): focusing a deep node session (or activating a plan window) draws the **whole ancestor path** — the session's node segment plus every ancestor plan↔owning-session segment up to the **top-level session** (§7.1). `App/NodeConnection.elm` builds the chain purely (`chainForSession`/`chainForPlan`, cycle-safe, unit-tested); all chain windows are raised top→bottom (`raiseChainWindows`); transport.js draws one bezier per segment (`.node-connection-overlay` / `.plan-connection-overlay` per segment, own z per curve); the plan↔session segment is now visible while a node session is focused (plan-e2e 7b updated) | ✅ done |
| P37 | **plan-window UI redesign** (user request — "DAG is the core"): the window body is the DAG canvas only; goal/meta/run log/saved path are hidden by default and opened via the title-bar "?" button as a floating info panel (Plan tab) — node clicks without a session open its Node tab (no right-side detail panel); run controls collapse to a compact overlay strip on the canvas top-right showing only state-valid buttons; **concurrency input removed** (effective = fixed 8, `defaultConcurrency`; future seam: dynamic from system load); **Export JSON removed** (`PlanSetExportPath`/`PlanExport`/`exportPath`/`viewPlanExport` deleted) | ✅ done |
| P38 | **re-run cascade** (user request): re-running a plan that already has an insertion point in its parent truncates the parent at the last `[Plan Result]`/`[Plan: <planId>]` message and re-inserts the new result (replace semantics, §7.4); per-level gates (output changed? user-input guard? top-level reached? visited set — no recursion_limit upward), recursive upward partial re-runs (`ResumeBranchFrom nodeId` resets the node + transitive downstream), parent node `Succeeded → WaitingForPlan` at re-run start; **before anything runs, a confirmation dialog shows the full impact chain and requires one-time authorization** (§7.4.2). Ancestry persisted via `meta.parent_plan_id`; closed ancestors reopened on confirm; **truncation is fork-based** — `fork_session` extended (Rust+Go) to carry node-session attributes, the fork's session.alaya is truly truncated so reopen survives restart (`Plan/Cascade.elm` pure + unit-tested, `ResumeBranchFrom` runner-tested) | ✅ done |

> Implementation deviations: the DAG renders in pure HTML/CSS (absolute-positioned
> divs + orthogonal connectors) because elm/svg isn't in the offline package
> cache; the effect is equivalent to SVG. Session creation is **serialized**
> (one in-flight create at a time; `planCreating`/`planCreateQueue` globally
> record `(planId, nodeId)`), and `SessionCreated` binds to the node via
> `PlanBindSession`. **Plan windows are multi-instance**
> (`planWindows : Dict String PlanWindow`, each window owns its run
> state/log/selected node/create queue), switched via the ⚙ system menu rather
> than a single overlay; `SendPrompt` resolves the node prompt text in the
> runner **at session bind (Starting→Running) and carries it with the effect**
> (`SendPrompt sid promptText`); the Update layer doesn't re-look-up — two early
> defects (① the runner never generated SendPrompt; ② after generating it, the
> Update layer looked the prompt up in the pre-step stale run state and the
> empty result was dropped) both caused node sessions that opened with no
> messages.

---

## 13. Decision Log

### Confirmed (explicit user instructions)
- **Don't modify AlayaCore** (constraint C1);
- built-in tool set is specified **via spawn arguments** like tool confirmation (`--builtin-tools`), config lives in settings.conf (per-preset, symmetric with tool_confirm);
- design is written into this document (phase records archived in docs/archive/TODO.md);
- **Plan Session entry (superseded by R2 — fixed plan mode)**: originally the
  user only describes the need, a dedicated menu entry created a role-locked,
  tool-less planner session with a `[Plan]` prefix. R2 removed the entry: every
  session carries the advisory planner hint via `--system` (each preset's
  system_prompt), and plan windows
  auto-create on detection.
- **plan JSON top-level `"type": "alayaface-plan"` marker (P26, user instruction)**:
  only ```json blocks carrying the explicit marker are treated as plans (plain
  code examples don't false-trigger); always written on save;
  **required, no backward compat** — missing or wrong value errors out directly
  (`Missing top-level "type": "alayaface-plan" marker` /
  `Not an AlayaFace plan: ...`).
- **bounded recursion + sub-plan auto-run (user instruction, replaces D14's
  unbounded trial period)**: every plan carries a persisted recursion depth
  (top-level = 1, sub-plan = parent + 1, required in meta.json); a
  cross-preset global config overlay (`~/.alayaface/global.conf`, RPCs
  `get_global_config`/`sync_global_config`, ⚙ → Global config) holds
  `recursion_limit` (default 8); node sessions of a plan with `depth > limit`
  get the **recursion guard** as `--system` (replacing the preset prompt —
  the model stops delegating);
  **only the top-level plan needs the user's Run click — sub-plans auto-run**
  at creation.
  **required, no backward compat** — missing or wrong value errors out directly
  (`Missing top-level "type": "alayaface-plan" marker` /
  `Not an AlayaFace plan: ...`).
- **re-run cascade with up-front confirmation (user instruction, P38,
  §7.4)**: re-running a plan uses replace semantics — the parent session is
  truncated at the plan's last `[Plan Result]` insertion point and the new
  result re-inserted, propagating upward level by level while the level's
  result actually changed; **before anything is truncated, a confirmation
  dialog shows the whole impact chain (ancestor plans + affected branches +
  truncated sessions + user messages that will be removed + child plans to
  close) and requires a single explicit authorization**; `recursion_limit`
  does NOT bound the upward walk (existing fixed hierarchy, visited set for
  cycle safety), only downward delegation.

### Defaults (not explicitly confirmed; implemented as follows, adjustable at review)
- `concurrency` default 8 (**fixed 8 in v1 — UI override removed, P37**; future: dynamic from system load);
- `default_max_attempts` default 3, retry backoff 2s;
- failure determination: SM task_error / SM error / session disconnect (**task timeouts were removed in R1** — a hung node stays Running until Stop / disconnect);
- downstream context: prompts support upstream output injection via `{{<taskId>.output}}` (P24 implemented; §8.6); unreferenced downstream prompts stay self-contained;
- Runner sessions `toolConfirm="allow"`;
- file location `~/.alayaface/plans/<planId>.json`; Resume v1 = rerun unfinished nodes;
- plans are read-only display (node editing v2);
- seed presets: Default / Fast / Deep / Data / Safe;
- graceful close (§8.3): close_session = **cancel → save → EOF → 5s grace → SIGKILL** (P25 cancel-first: cancel the task and save up to the cancel point, don't wait for completion); kill_child/KillChild = EOF → 3s grace → SIGKILL;
- ~~the plan header can override concurrency (1–8, empty = the plan JSON's concurrency; P14 implemented)~~ — **removed (P37)**: the header input is gone, effective concurrency is fixed at 8 (`defaultConcurrency`); future: dynamic from system load (§7.1);
- **per-plan working directory** (§8.4): node sessions' cwd = `plans/<planId>/work/`; normal sessions keep the backend cwd (P16 implemented).

### Pending (v2, non-blocking)
- node `outputs` field (artifact descriptions; stored but unused for now);
- true checkpoint resume (resume the child process);
- MCP-only mode (`builtin_tools: "none"`).

---

## 14. References

- `docs/go-backend.md` — Go backend contract (field naming / error messages / command map)
- `docs/manual-acceptance.md` — manual acceptance checklist for GUI environments (follow when a GUI is available)
- `src-elm/src/Session/Protocol.elm` — event decoding contract
- `src-elm/src/Session/Handlers.elm` — existing task status / tool call handling
- `src-tauri/src/dirs.rs` / `src-go/internal/dirs/dirs.go` — preset/session directory structure
- `src-tauri/src/commands/settings.rs` — existing settings.conf implementation (builtin_tools symmetric reference)
- old Go backend working notes archived to `docs/archive/go-backend-todo.md`
