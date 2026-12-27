// ─── Transport: Elm ports ↔ Tauri (Rust) / HTTP+WS (Go) ────────────
//
// Plain JS, no modules. Two backends, one transport interface:
//
//   Tauri (Rust)   → window.__TAURI__ present → tauriTransport()
//                    invoke = __TAURI__.core.invoke
//                    onEvent = __TAURI__.event.listen
//   Go (HTTP/WS)   → no __TAURI__ → httpTransport()
//                    invoke = fetch POST /rpc/{cmd}
//                    onEvent = WebSocket /ws ({type, payload} messages)
//
// This file wires the Elm RPC ports to the transport and registers the
// backend event listeners. DOM/overlay concerns live in overlay.js
// (scrollbar, canvas zoom, cursor/scroll ports) and chain.js
// (connection-chain SVG overlays) — M4/D5 split of the former
// transport.js. The Elm port wiring is identical for both backends.

(function () {
  "use strict";

  // Shared typed port subscribe with safety check — ONE implementation
  // for transport.js, chain.js and overlay.js (each used to carry its
  // own copy and drift apart). The `tag` names the reporting file so a
  // missing port is attributable. Created before any of the bridge
  // files' init() runs (transport.js drives their init).
  window.AlayaPorts = {
    on: function (app, port, cb, tag) {
      var p = app && app.ports ? app.ports[port] : null;
      if (!p) { console.warn((tag || "bridge") + ": port not found:", port); return; }
      if (!p.subscribe) { console.warn((tag || "bridge") + ": port has no subscribe:", port); return; }
      p.subscribe(function (v) { cb(v); });
    },
  };

  // Per-page client identity. Persisted in sessionStorage so a page
  // REFRESH keeps the same id (its orphaned sessions are reclaimable),
  // while a new tab gets its own id. close_all_sessions / create /
  // resume carry it so one tab's page load never closes another tab's
  // live sessions (the Go backend is reachable from several clients
  // over LAN/SSH port forwarding).
  var clientId = (function () {
    try {
      var id = window.sessionStorage.getItem("alayaface-client-id");
      if (!id) {
        id = "c-" + Math.random().toString(36).slice(2) + Date.now().toString(36);
        window.sessionStorage.setItem("alayaface-client-id", id);
      }
      return id;
    } catch (e) {
      return "c-" + Date.now().toString(36);
    }
  })();

  // Go backend --token mode: the server injects the token into the
  // served index document as <meta name="alayaface-token"> (Tauri has no
  // token). Every RPC carries it as Authorization: Bearer and the WS URL
  // gets ?token= — without this the documented --token mode would reject
  // all requests from the shipped client (401 on every call, WS handshake
  // failure).
  var backendToken = (function () {
    try {
      var m = document.querySelector('meta[name="alayaface-token"]');
      return m ? (m.getAttribute("content") || "") : "";
    } catch (e) {
      return "";
    }
  })();

  // ─── Transport ────────────────────────────────────────────────────
  // interface:
  //   invoke(cmd, args, timeoutMs?, opts?) → Promise<result>
  //       (Tauri invoke parity; timeoutMs bounds the HTTP fetch only —
  //        the Tauri transport has no client-side abort. opts.keepalive
  //        marks a request that must outlive the page; Tauri ignores both.)
  //   onEvent(name, cb) → unlisten | Promise<unlisten>

  function tauriTransport() {
    var invoke = window.__TAURI__.core.invoke;
    var listen = window.__TAURI__.event.listen;
    return {
      invoke: function (cmd, args) {
        return invoke(cmd, args);
      },
      onEvent: function (name, cb) {
        return listen(name, function (ev) { cb(ev.payload); });
      },
    };
  }

  function httpTransport() {
    var ws = null;
    var listeners = {}; // event name → [cb]
    var stopped = false;
    var retryDelay = 1000; // ms, backs off up to 10s; resets on connect

    // Stop reconnecting when the page goes away.
    window.addEventListener("beforeunload", function () { stopped = true; });

    function connect() {
      var proto = location.protocol === "https:" ? "wss" : "ws";
      var wsUrl = proto + "://" + location.host + "/ws";
      if (backendToken) {
        wsUrl += "?token=" + encodeURIComponent(backendToken);
      }
      try {
        ws = new WebSocket(wsUrl);
      } catch (e) {
        scheduleReconnect();
        return;
      }
      ws.onopen = function () { retryDelay = 1000; };
      ws.onmessage = function (ev) {
        var msg;
        try { msg = JSON.parse(ev.data); } catch (e) { return; }
        var cbs = listeners[msg.type] || [];
        for (var i = 0; i < cbs.length; i++) { cbs[i](msg.payload); }
      };
      ws.onclose = function () {
        if (stopped) return;
        scheduleReconnect();
      };
      ws.onerror = function () { /* onclose follows */ };
    }
    function scheduleReconnect() {
      setTimeout(connect, retryDelay);
      retryDelay = Math.min(retryDelay * 2, 10000);
    }
    connect();

    return {
      invoke: function (cmd, args, timeoutMs, opts) {
        // Abort long-hanging requests so the UI never waits forever on a
        // stalled backend. The default (60s) covers normal RPCs; callers
        // with a longer backend budget (asr_transcribe allows 120s) pass
        // an explicit timeout. The Tauri transport has no abort at all.
        var limit = (typeof timeoutMs === "number" && timeoutMs > 0) ? timeoutMs : 60000;
        var controller = (typeof AbortController !== "undefined") ? new AbortController() : null;
        var timer = controller ? setTimeout(function () { controller.abort(); }, limit) : null;
        var headers = { "Content-Type": "application/json" };
        if (backendToken) {
          headers["Authorization"] = "Bearer " + backendToken;
        }
        // opts.keepalive: let this request outlive the page (the layout
        // flush on unload). Browsers cap a keepalive body at 64 KiB, which
        // the bounded ui.conf (maxStoredWindows=200 rects) fits by an order
        // of magnitude — and it is the reason that cap is the client's job.
        return fetch("/rpc/" + cmd, {
          method: "POST",
          headers: headers,
          body: JSON.stringify(args || {}),
          signal: controller ? controller.signal : undefined,
          keepalive: !!(opts && opts.keepalive),
        }).then(function (res) {
          return res.text().then(function (text) {
            var body = null;
            if (text) {
              try { body = JSON.parse(text); } catch (e) { body = null; }
            }
            if (!res.ok) {
              var err = new Error((body && body.error) || ("HTTP " + res.status));
              err.message = (body && body.error) || ("HTTP " + res.status);
              throw err;
            }
            return body;
          });
        }).finally(function () {
          if (timer) clearTimeout(timer);
        });
      },
      onEvent: function (name, cb) {
        (listeners[name] = listeners[name] || []).push(cb);
        return function () {
          listeners[name] = (listeners[name] || []).filter(function (f) { return f !== cb; });
        };
      },
    };
  }

  var transport = null;

  // ─── App init ─────────────────────────────────────────────────────

  function init() {
    var root = document.getElementById("root");
    if (!root) { console.error("No #root element"); return; }

    // 1. Create Elm app
    var app = Elm.Main.init({ flags: null, node: root });

    // Helper: typed subscribe with safety check (shared impl in
    // window.AlayaPorts — transport/chain/overlay used to each carry a
    // copy).
    function on(port, cb) {
      window.AlayaPorts.on(app, port, cb, "bridge");
    }

    // Surface a backend RPC failure to the Elm UI (clears stuck
    // "Sending…" states, shows the reason in the session status line).
    function rpcError(kind, sessionId, err) {
      var message = String((err && err.message) || err);
      app.ports.onRpcError.send({
        kind: kind,
        sessionId: sessionId || "",
        message: message,
      });
      console.error("[" + kind + "] failed:", message);
    }

    // Diagnostic sink for Ports.logWarn: a backend event the client cannot
    // parse otherwise vanishes, and the transcript looks alive while it has
    // silently stopped updating — the window is normal, the console is
    // empty. No UI, no state — just a line that survives a bug report.
    on("logWarn", function (msg) {
      console.warn("[alayaface] " + msg);
    });

    // 2. Subscribe to all Elm ports SYNCHRONOUSLY

    on("createSession", function (data) {
      transport.invoke("create_session", {
        binaryPath: "", configPath: "",
        toolConfirm: data.toolConfirm || null,
        preset: data.preset || null,
        // Preserve an explicit empty string: Plan Sessions pass
        // builtinTools="" → NO builtin tools (the planner must not
        // execute tools). `|| null` would turn "" into null.
        builtinTools: (data.builtinTools === undefined || data.builtinTools === null)
          ? null : data.builtinTools,
        systemPrompt: data.systemPrompt || null,
        workDir: data.workDir || null,
        // Plan node sessions are stored nested on disk:
        // sessions/<originSessionId>/plans/<planId>/<nodeId>/<uuid>/
        // (plain sessions omit all three).
        planId: (data.planId === undefined || data.planId === null) ? null : data.planId,
        nodeId: (data.nodeId === undefined || data.nodeId === null) ? null : data.nodeId,
        originSessionId: (data.originSessionId === undefined || data.originSessionId === null)
          ? null : data.originSessionId,
        clientId: clientId,
      }).then(function (id) { app.ports.onSessionCreated.send(id); })
        .catch(function (err) {
          console.error("create_session failed:", err);
          app.ports.onSessionCreateError.send(String((err && err.message) || err));
        });
    });

    // In-flight close_session promises keyed by session id. "Close and
    // Delete" fires closeSession and deleteSessionDir back to back; the
    // backend delete_session_dir must NOT remove the directory while
    // the graceful close is still saving — RemoveAll can then lose the
    // race against alayacore's save (the final rmdir hits ENOTEMPTY),
    // leaving an orphan dir containing only session.alaya: no
    // session.refs.json → invisible in the session manager and
    // undeletable from the UI. deleteSessionDir therefore waits for the
    // same session's close_session to resolve first.
    var pendingCloses = {};
    on("closeSession", function (data) {
      var p = transport.invoke("close_session", { sessionId: data.sessionId })
        .catch(function (err) { rpcError("close_session", data.sessionId, err); })
        .finally(function () { delete pendingCloses[data.sessionId]; });
      pendingCloses[data.sessionId] = p;
    });

    on("sendPrompt", function (data) {
      transport.invoke("alayacore_send_prompt", {
        sessionId: data.sessionId, text: data.text, media: data.media,
      }).catch(function (err) { rpcError("send_prompt", data.sessionId, err); });
    });

    on("cancelTask", function (data) {
      transport.invoke("alayacore_cancel", { sessionId: data.sessionId })
        .catch(function (err) { rpcError("cancel_task", data.sessionId, err); });
    });

    on("setModel", function (data) {
      transport.invoke("alayacore_model_set", {
        sessionId: data.sessionId, modelId: data.modelId,
      }).catch(function (err) { rpcError("model_set", data.sessionId, err); });
    });

    on("setReasoningLevel", function (data) {
      transport.invoke("alayacore_reason", {
        sessionId: data.sessionId, level: data.level,
      }).catch(function (err) { rpcError("reason", data.sessionId, err); });
    });

    on("writeSessionModels", function (data) {
      var sessionId = (data && data.sessionId) || "";
      transport.invoke("alayacore_write_session_models", {
        sessionId: sessionId, config: data.config,
      })
        .then(function () {
          app.ports.onSessionModelsWriteResult.send({
            sessionId: sessionId, ok: true, error: "",
          });
        })
        .catch(function (err) {
          app.ports.onSessionModelsWriteResult.send({
            sessionId: sessionId, ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("listDefaultModels", function (data) {
      transport.invoke("list_default_models", { binaryPath: "", preset: (data && data.preset) || "" })
        .then(function (res) {
          app.ports.onDefaultModelsList.send({
            ok: true,
            models: (res && res.models) || [],
            active_id: (res && res.active_id) || null,
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onDefaultModelsList.send({
            ok: false, models: [], active_id: null,
            error: String((err && err.message) || err),
          });
        });
    });

    on("setDefaultModel", function (data) {
      const modelId = (data && data.modelId) || 0;
      transport.invoke("set_default_model", {
        preset: (data && data.preset) || "",
        modelId: modelId,
      })
        .then(function () {
          app.ports.onDefaultModelSetResult.send({ ok: true, modelId: modelId, error: "" });
        })
        .catch(function (err) {
          app.ports.onDefaultModelSetResult.send({
            ok: false, modelId: modelId, error: String((err && err.message) || err),
          });
        });
    });

    on("syncDefaultModels", function (data) {
      transport.invoke("sync_default_models", {
        binaryPath: "", config: data.config, preset: (data && data.preset) || "",
      })
        .then(function () {
          app.ports.onDefaultModelsSyncResult.send({ ok: true, error: "" });
        })
        .catch(function (err) {
          app.ports.onDefaultModelsSyncResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("listDefaultMcp", function (data) {
      transport.invoke("list_default_mcp", { preset: (data && data.preset) || "" })
        .then(function (res) {
          // The backend returns the file verbatim; Elm parses it (the schema
          // lives in App/McpConfig.elm, not in either backend).
          app.ports.onDefaultMcpList.send({
            ok: true, text: (res && res.text) || "", error: "",
          });
        })
        .catch(function (err) {
          app.ports.onDefaultMcpList.send({
            ok: false, text: "", error: String((err && err.message) || err),
          });
        });
    });

    on("syncDefaultMcp", function (data) {
      transport.invoke("sync_default_mcp", {
        config: data.config, preset: (data && data.preset) || "",
      })
        .then(function () {
          app.ports.onDefaultMcpSyncResult.send({ ok: true, error: "" });
        })
        .catch(function (err) {
          app.ports.onDefaultMcpSyncResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("listGlobalSettings", function (data) {
      transport.invoke("get_global_settings", { preset: (data && data.preset) || "" })
        .then(function (res) {
          app.ports.onGlobalSettingsList.send({
            ok: true,
            tool_confirm: (res && res.tool_confirm) || "",
            builtin_tools: (res && res.builtin_tools) || "",
            system_prompt: (res && res.system_prompt) || "",
            reasoning_level: (res && typeof res.reasoning_level === "number")
              ? res.reasoning_level : 1,
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onGlobalSettingsList.send({
            ok: false, tool_confirm: "", builtin_tools: "", system_prompt: "",
            reasoning_level: 1,
            error: String((err && err.message) || err),
          });
        });
    });

    on("syncGlobalSettings", function (data) {
      transport.invoke("sync_global_settings", {
        config: JSON.stringify({
          tool_confirm: data.toolConfirm || "",
          builtin_tools: data.builtinTools || "",
          system_prompt: data.systemPrompt || "",
          reasoning_level: (data.reasoningLevel === undefined || data.reasoningLevel === null)
            ? 1 : data.reasoningLevel,
        }),
        preset: (data && data.preset) || "",
      })
        .then(function () {
          app.ports.onGlobalSettingsSyncResult.send({ ok: true, error: "" });
        })
        .catch(function (err) {
          app.ports.onGlobalSettingsSyncResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("getGlobalConfig", function () {
      transport.invoke("get_global_config")
        .then(function (res) {
          app.ports.onGlobalConfigGet.send({
            ok: true,
            recursion_limit: (res && typeof res.recursion_limit === "number") ? res.recursion_limit : 8,
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onGlobalConfigGet.send({
            ok: false, recursion_limit: 8,
            error: String((err && err.message) || err),
          });
        });
    });

    on("syncGlobalConfig", function (data) {
      transport.invoke("sync_global_config", {
        config: JSON.stringify({ recursion_limit: data.recursionLimit }),
      })
        .then(function (res) {
          app.ports.onGlobalConfigSync.send({
            ok: true,
            recursion_limit: (res && typeof res.recursion_limit === "number") ? res.recursion_limit : data.recursionLimit,
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onGlobalConfigSync.send({
            ok: false, recursion_limit: data.recursionLimit,
            error: String((err && err.message) || err),
          });
        });
    });

    on("getAsrConfig", function () {
      transport.invoke("get_asr_config")
        .then(function (res) {
          app.ports.onAsrConfigGet.send({
            ok: true,
            active: (res && res.active) || "",
            profiles: (res && res.profiles) || [],
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onAsrConfigGet.send({
            ok: false, active: "", profiles: [],
            error: String((err && err.message) || err),
          });
        });
    });

    on("syncAsrConfig", function (data) {
      transport.invoke("sync_asr_config", { config: data.config })
        .then(function (res) {
          app.ports.onAsrConfigSync.send({
            ok: true,
            active: (res && res.active) || "",
            profiles: (res && res.profiles) || [],
            error: "",
          });
        })
        .catch(function (err) {
          app.ports.onAsrConfigSync.send({
            ok: false, active: "", profiles: [],
            error: String((err && err.message) || err),
          });
        });
    });

    // ─── Layout store (ui.conf, F3) ───────────────────────────────────
    //
    // `get_ui_config` answers { ok, version, config } — `config` is the
    // stored document verbatim, or null when there is no file yet.
    // `sync_ui_config` takes { config } = a whole document assembled by Elm
    // (App/UiConfig.elm owns the schema; App/UiLayout.elm owns when a write
    // is worth making). Nothing is validated here: both backends check the
    // SHAPE and refuse a truncated document, which is the only place a
    // refusal is meaningful. `version` is not forwarded — the decoder reads
    // the version out of the document itself, and a bridge-level copy of it
    // could only ever disagree with the file.

    on("getUiConfig", function () {
      transport.invoke("get_ui_config")
        .then(function (res) {
          app.ports.onUiConfigGet.send({
            ok: !!(res && res.ok !== false),
            config: (res && res.config !== undefined) ? res.config : null,
            error: (res && res.error) || "",
          });
        })
        .catch(function (err) {
          // A layout that cannot be read is not an error the user acts on:
          // the board simply gets the placement rules. Report it, keep going.
          app.ports.onUiConfigGet.send({ ok: false, config: null, error: String((err && err.message) || err) });
        });
    });

    on("syncUiConfig", function (data) {
      // keepalive ONLY when Elm marks the write as its teardown flush
      // (`data.teardown`): a plain fetch is cancelled as the page goes away, and
      // this is the one request whose whole purpose is to survive that. It is
      // still best effort (SD16) — correctness rests on the interaction-end
      // writes. Not on every save: browsers cap the bytes a page may send with
      // keepalive, so marking all of them would fail the ordinary writes that
      // come later in the same session.
      transport.invoke("sync_ui_config", { config: data.config }, undefined, { keepalive: !!data.teardown })
        .then(function () {
          app.ports.onUiConfigSync.send({ ok: true, error: "" });
        })
        .catch(function (err) {
          app.ports.onUiConfigSync.send({ ok: false, error: String((err && err.message) || err) });
        });
    });

    // Session label (G-series): write-only here. Reads ride list_session_dirs,
    // because the manager must name sessions that are NOT open. `document` is
    // the client's own JSON (Session/Labels.elm owns the schema) and nothing is
    // validated in this pipe — both backends check the SHAPE and refuse, which
    // is the only place a refusal is meaningful (SD-G16: this reply is its own
    // message so a failed name cannot be blamed on another writer).
    on("syncSessionLabel", function (data) {
      // `sessionId` is echoed into the reply on purpose. This pipe decides
      // nothing about the name — but a failure has to say WHICH session it was
      // about, or Elm can only report "a name failed to save" while the manager
      // lists thirty of them. The backends cannot do this (both answer with
      // their own success shape, and the error path throws a bare message that
      // `invoke` turns into a rejection here), and this is the one place that
      // has seen the request and the outcome together.
      transport.invoke("sync_session_label", {
        sessionId: data.sessionId,
        document: data.document,
      }).then(function (res) {
        app.ports.onSessionLabelSync.send({
          ok: true,
          error: "",
          sessionId: data.sessionId,
          written: res && res.written,
          removed: !!(res && res.removed),
        });
      }).catch(function (err) {
        app.ports.onSessionLabelSync.send({
          ok: false,
          error: String((err && err.message) || err),
          sessionId: data.sessionId,
        });
      });
    });

    // Best-effort flush at teardown (SD16). This sends NO document and decides
    // NOTHING: it nudges Elm, which owns the store and may or may not answer
    // with a write. Over Tauri the webview is already going away; over HTTP the
    // request survives only because sync_ui_config above is keepalive. Losing it
    // costs at most the last unsettled wheel-zoom burst.
    window.addEventListener("beforeunload", function () {
      if (app && app.ports && app.ports.onUiFlush) {
        app.ports.onUiFlush.send({});
      }
    });

    on("listPresets", function () {
      transport.invoke("list_presets")
        .then(function (presets) {
          app.ports.onPresetsList.send({ ok: true, presets: presets, error: "" });
        })
        .catch(function (err) {
          app.ports.onPresetsList.send({
            ok: false, presets: [], error: String((err && err.message) || err),
          });
        });
    });

    on("copyPreset", function (data) {
      transport.invoke("copy_preset", {
        source: (data && data.source) || "", name: (data && data.name) || "",
      })
        .then(function () { app.ports.onPresetActionResult.send({ ok: true, error: "" }); })
        .catch(function (err) {
          app.ports.onPresetActionResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("renamePreset", function (data) {
      transport.invoke("rename_preset", {
        oldName: data.oldName || "", newName: data.newName || "",
      })
        .then(function () { app.ports.onPresetActionResult.send({ ok: true, error: "" }); })
        .catch(function (err) {
          app.ports.onPresetActionResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("deletePreset", function (data) {
      transport.invoke("delete_preset", { name: data.name || "" })
        .then(function () { app.ports.onPresetActionResult.send({ ok: true, error: "" }); })
        .catch(function (err) {
          app.ports.onPresetActionResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    // Preset Manager drag-to-reorder: the full ordered name list is
    // persisted by the backend (preset_order.conf).
    on("reorderPresets", function (data) {
      transport.invoke("reorder_presets", { names: (data && data.names) || [] })
        .then(function () { app.ports.onPresetActionResult.send({ ok: true, error: "" }); })
        .catch(function (err) {
          app.ports.onPresetActionResult.send({
            ok: false, error: String((err && err.message) || err),
          });
        });
    });

    on("confirmTool", function (data) {
      transport.invoke("alayacore_confirm", {
        sessionId: data.sessionId, id: data.id, allowed: data.allowed,
      }).catch(function (err) { rpcError("tool_confirm", data.sessionId, err); });
    });

    on("sendMcpDecline", function (data) {
      transport.invoke("alayacore_mcp_decline", {
        sessionId: data.sessionId, server: data.server,
      }).catch(function (err) { rpcError("mcp_decline", data.sessionId, err); });
    });

    on("sendMcpCancel", function (data) {
      transport.invoke("alayacore_mcp_cancel", { sessionId: data.sessionId })
        .catch(function (err) { rpcError("mcp_cancel", data.sessionId, err); });
    });

    // Startup check: probe the alayacore binary once on init so the home
    // screen can show a "not found" banner if the binary is missing
    // (without this, the user only learns at New Session → spawn time,
    // and the error is buried in the session-create flow).
    on("checkAlayacore", function () {
      transport.invoke("check_alayacore", {})
        .then(function (res) {
          app.ports.onAlayacoreCheck.send({
            ok: !!(res && res.ok),
            path: (res && res.path) || "",
            error: (res && res.error) || "",
          });
        })
        .catch(function (err) {
          app.ports.onAlayacoreCheck.send({
            ok: false, path: "",
            error: String((err && err.message) || err),
          });
        });
    });

    on("forkSession", function (data) {
      transport.invoke("fork_session", {
        sourceSessionId: data.sourceSessionId,
        historyId: data.historyId,
        binaryPath: "",
      }).then(function (id) { app.ports.onSessionCreated.send(id); })
        .catch(function (err) { console.error("fork_session failed:", err); });
    });

    // P38: cascade fork — like fork_session but for the re-run cascade's
    // history truncation: the fork carries the node-session attributes so
    // it replaces the parent session in place. The result (success or
    // failure) arrives on the DEDICATED onCascadeForkResult port — the
    // app then routes a success through SessionCreated itself, so the
    // fork's window registration AND the adoption (meta binding rewrite)
    // happen in ONE update: the fork session never renders with the stale
    // pre-fork binding, and a user-created session that races the fork can
    // never be mistaken for it (only this result event triggers the
    // adoption path).
    on("cascadeForkSession", function (data) {
      transport.invoke("fork_session", {
        sourceSessionId: data.sourceSessionId,
        historyId: data.historyId,
        binaryPath: "",
        toolConfirm: data.toolConfirm,
        preset: data.preset,
        builtinTools: data.builtinTools,
        systemPrompt: data.systemPrompt,
        workDir: data.workDir,
        planId: data.planId,
        nodeId: data.nodeId,
        originSessionId: data.originSessionId,
        clientId: clientId,
      }).then(function (id) {
        app.ports.onCascadeForkResult.send({ ok: true, sessionId: id, error: "" });
      }).catch(function (err) {
        console.error("cascade fork_session failed:", err);
        app.ports.onCascadeForkResult.send({
          ok: false, sessionId: "", error: String((err && err.message) || err),
        });
      });
    });

    on("resumeSession", function (data) {
      transport.invoke("resume_session", {
        sessionId: data.sessionId, binaryPath: "",
        workDir: (data && data.workDir) || null,
        planId: (data && data.planId) || null,
        nodeId: (data && data.nodeId) || null,
        originSessionId: (data && data.originSessionId) || null,
        clientId: clientId,
      }).then(function (id) {
        app.ports.onSessionCreated.send(id);
        app.ports.onSessionActionResult.send({ ok: true, error: "", kind: "resume" });
      }).catch(function (err) {
        console.error("resume_session failed:", err);
        app.ports.onSessionActionResult.send({
          ok: false, error: String((err && err.message) || err), kind: "resume",
        });
        transport.invoke("list_session_dirs").then(function (dirs) {
          app.ports.onSessionDirs.send({ ok: true, dirs: dirs, error: "" });
        }).catch(function (err) {
          app.ports.onSessionDirs.send({
            ok: false, dirs: [], error: String((err && err.message) || err),
          });
        });
      });
    });

    on("listSessionDirs", function () {
      transport.invoke("list_session_dirs")
        .then(function (dirs) {
          app.ports.onSessionDirs.send({ ok: true, dirs: dirs, error: "" });
        })
        .catch(function (err) {
          app.ports.onSessionDirs.send({
            ok: false, dirs: [], error: String((err && err.message) || err),
          });
        });
    });

    // Page load: reclaim sessions orphaned by a previous page (refresh).
    // Their windows are gone but the backend still holds the handles;
    // without this, resume_session keeps failing with "Session is
    // already active" until the backend process is restarted. The
    // clientId scopes the reclaim to THIS page's sessions — a second
    // tab (new id) or another client's live sessions are untouched.
    on("closeAllSessions", function () {
      transport.invoke("close_all_sessions", { clientId: clientId }).catch(function (err) {
        console.error("close_all_sessions failed:", err);
      });
    });

    on("deleteSessionDir", function (data) {
      // "Close and Delete" already sent closeSession for this id: wait
      // for the graceful close (cancel → save → EOF → child exit) to
      // finish before RemoveAll, so alayacore's save cannot race the
      // directory removal and orphan a session.alaya-only ghost dir.
      var wait = pendingCloses[data.sessionId] || Promise.resolve();
      wait.then(function () {
        return transport.invoke("delete_session_dir", {
          sessionId: data.sessionId,
          planId: (data && data.planId) || null,
          nodeId: (data && data.nodeId) || null,
          originSessionId: (data && data.originSessionId) || null,
        });
      })
        .then(function () {
          // Reflect the deletion immediately
          transport.invoke("list_session_dirs").then(function (dirs) {
            app.ports.onSessionDirs.send({ ok: true, dirs: dirs, error: "" });
          }).catch(function (err) {
            app.ports.onSessionDirs.send({
              ok: false, dirs: [], error: String((err && err.message) || err),
            });
          });
          app.ports.onSessionActionResult.send({ ok: true, error: "", kind: "delete" });
        })
        .catch(function (err) {
          console.error("delete_session_dir failed:", err);
          app.ports.onSessionActionResult.send({
            ok: false, error: String((err && err.message) || err), kind: "delete",
          });
        });
    });

    on("fsListDir", function (data) {
      transport.invoke("fs_list_dir", { path: data.path })
        .then(function (entries) {
          app.ports.onFsListDir.send({
            reqId: data.reqId, ok: true, entries: entries, error: "",
          });
        })
        .catch(function (err) {
          // Surface the failure (with the reqId so Elm routes it to the
          // right flow) instead of silently dropping it — a swallowed
          // failure used to leave the file picker stuck in loading and
          // the plan-meta scan spinning forever.
          app.ports.onFsListDir.send({
            reqId: data.reqId, ok: false, entries: [],
            error: String((err && err.message) || err),
          });
        });
    });

    on("fsHomeDir", function () {
      transport.invoke("fs_home_dir")
        .then(function (home) {
          app.ports.onFsHomeDir.send({ ok: true, home: home, error: "" });
        })
        .catch(function (err) {
          app.ports.onFsHomeDir.send({
            ok: false, home: "", error: String((err && err.message) || err),
          });
        });
    });

    on("fsResolvePath", function (data) {
      transport.invoke("fs_resolve_path", { path: data.path })
        .then(function (res) {
          app.ports.onFsResolvePath.send({
            ok: true, resolved: res.resolved, exists: res.exists, isDir: res.isDir, error: "",
          });
        })
        .catch(function (err) {
          app.ports.onFsResolvePath.send({
            ok: false, resolved: "", exists: false, isDir: false,
            error: String((err && err.message) || err),
          });
        });
    });

    on("fsReadFileDataUri", function (data) {
      transport.invoke("fs_read_file_data_uri", { path: data.path })
        .then(function (uri) {
          app.ports.onFsReadFileDataUri.send({ ok: true, uri: uri, error: "" });
        })
        .catch(function (err) {
          app.ports.onFsReadFileDataUri.send({
            ok: false, uri: "", error: String((err && err.message) || err),
          });
        });
    });

    on("fsWriteFileText", function (data) {
      transport.invoke("fs_write_file_text", {
        path: data.path,
        content: data.content,
        createParents: !!data.createParents,
      }).then(function () {
        app.ports.onFsWriteResult.send({ ok: true, error: "" });
      }).catch(function (err) {
        app.ports.onFsWriteResult.send({
          ok: false, error: String((err && err.message) || err),
        });
      });
    });

    on("fsReadFileText", function (data) {
      transport.invoke("fs_read_file_text", { path: data.path })
        .then(function (content) {
          app.ports.onFsReadResult.send({
            reqId: data.reqId, ok: true, content: content, error: "",
          });
        })
        .catch(function (err) {
          app.ports.onFsReadResult.send({
            reqId: data.reqId, ok: false, content: "",
            error: String((err && err.message) || err),
          });
        });
    });

    on("objectPut", function (data) {
      transport.invoke("object_put", { content: data.content })
        .then(function (res) {
          app.ports.onObjectPut.send({
            reqId: data.reqId, ok: true, hash: (res && res.hash) || "", error: "",
          });
        })
        .catch(function (err) {
          app.ports.onObjectPut.send({
            reqId: data.reqId, ok: false, hash: "",
            error: String((err && err.message) || err),
          });
        });
    });

    on("objectGet", function (data) {
      transport.invoke("object_get", { hash: data.hash })
        .then(function (content) {
          app.ports.onObjectGet.send({
            reqId: data.reqId, ok: true, content: content, error: "",
          });
        })
        .catch(function (err) {
          app.ports.onObjectGet.send({
            reqId: data.reqId, ok: false, content: "",
            error: String((err && err.message) || err),
          });
        });
    });

    on("startMcpAuthFlow", function (data) {
      transport.invoke("start_mcp_auth_flow", {
        sessionId: data.sessionId,
        serverName: data.serverName,
        authUrl: data.authUrl,
      }).catch(function (err) { rpcError("mcp_auth", data.sessionId, err); });
    });

    on("fillMcpAuthUrl", function (data) {
      transport.invoke("fill_mcp_auth_url", {
        sessionId: data.sessionId,
        serverName: data.serverName,
        authUrl: data.authUrl,
      }).then(function (url) {
        navigator.clipboard.writeText(url).catch(function (e) {
          console.error("copyToClipboard failed:", e);
        });
      }).catch(function (err) {
        // Surface the failure (dead session / backend error) so Elm can
        // release the running-auth marker instead of sticking forever.
        rpcError("mcp_auth", data.sessionId, err);
      });
    });

    // 3. Register backend event listeners (Tauri events / WS messages)
    Promise.all([
      transport.onEvent("tlv-delta", function (payload) { app.ports.onDelta.send(payload); }),
      transport.onEvent("tlv-frame", function (payload) { app.ports.onFrame.send(payload); }),
      transport.onEvent("core-status", function (payload) { app.ports.onStatus.send(payload); }),
    ]).then(function () {
      console.log("[bridge] event listeners ready");
    }).catch(function (e) {
      console.error("[bridge] listen() failed:", e);
    });
    // DOM/overlay modules (split files, same IIFE-scope pattern):
    //   chain.js   — connection-chain SVG overlays (P36)
    //   overlay.js — overlay scrollbar (P37), canvas zoom, cursor/scroll ports
    window.AlayaChain.init(app);
    window.AlayaOverlay.init(app, root, transport);
    installPointerPipe(app);
    installAttachmentDrop(app);

    // (There used to be a step 5 here: the OS window's maximize state,
    // forwarded on startup and on every resize into Model.isMaximized. Nothing
    // ever read that field — not the view, not a gesture gate, not a test — and
    // F4.1 deleted the whole chain. OS maximize is not a state AlayaFace has an
    // opinion about: the app fills whatever viewport it is given, and the
    // viewport size it does care about arrives through Browser.Events.onResize
    // → RequerySize. Keeping the pipe cost a listener and an RPC per session for
    // a value that could not be observed.)
  }

  // ─── Pointer input pipe (touch & pointer design D1/D2) ─────────────
  //
  // A DUMB pipe — no gesture logic here. It classifies the pointerdown
  // target, captures + preventDefaults draggable surfaces (so move/up
  // keep flowing even when released outside the window, and the compat
  // mouse events are suppressed for a single input path), and forwards
  // every raw event to Elm. The gesture state machine (drag / pinch /
  // long-press) lives in App/Update + App/Pointer and is elm-tested.
  //
  // Classification order matters: handles and bars are INSIDE panels,
  // so check the most specific selectors first. Plan windows carry
  // both .plan-panel and .session-panel (they are session panels), so
  // plan kinds are decided by presence of .plan-panel.
  var DRAGGABLE = [".main-content", ".session-bar", ".resize-handle"];

  function pointerTargetKind(e) {
    var t = e.target;
    if (!t || typeof t.closest !== "function") return "other";
    if (t.closest(".resize-handle")) {
      return t.closest(".plan-panel") ? "plan-handle" : "session-handle";
    }
    if (t.closest(".session-bar")) {
      return t.closest(".plan-panel") ? "plan-bar" : "session-bar";
    }
    if (t.closest(".global-menu")) return "menu";
    if (t.closest(".overlay") || t.closest(".ctx-overlay") || t.closest(".ctx-menu")) return "overlay";
    if (t.closest(".session-panel")) return "content";
    if (t.closest("#main-content")) return "canvas";
    return "other";
  }

  function pointerPayload(e, kind) {
    var t = e.target;
    var panel = (t && t.closest) ? t.closest(".session-panel") : null;
    var plan = (t && t.closest) ? t.closest(".plan-panel") : null;
    var handle = (t && t.closest) ? t.closest(".resize-handle") : null;
    return {
      pointerId: e.pointerId,
      pointerType: e.pointerType || "mouse",
      button: e.button,
      clientX: e.clientX,
      clientY: e.clientY,
      targetKind: kind,
      sessionId: (panel && panel.dataset) ? (panel.dataset.session || "") : "",
      planId: (plan && plan.dataset) ? (plan.dataset.plan || "") : "",
      handle: (handle && handle.dataset) ? (handle.dataset.handle || "") : "",
    };
  }

  function isDraggable(kind) {
    return kind === "canvas" || kind === "session-bar" || kind === "plan-bar" ||
           kind === "session-handle" || kind === "plan-handle";
  }

  function isPrimary(e) {
    // Primary contact: left button (mouse/pen) or any touch contact.
    return e.button === 0 || e.pointerType !== "mouse";
  }

  function installPointerPipe(app) {
    // Long-press menu: Elm opens the global menu on a 500ms touch hold
    // (App/Pointer.longPressMs). The finger release produces a click
    // that would bubble to .app and close the menu it just opened, so
    // when Elm says the menu opened we swallow exactly the next click
    // (a new pointerdown — any new gesture — re-arms the swallow).
    var swallowNextClick = false;
    if (app.ports.longPressMenuOpened && app.ports.longPressMenuOpened.subscribe) {
      app.ports.longPressMenuOpened.subscribe(function () { swallowNextClick = true; });
    }
    document.addEventListener("click", function (e) {
      if (swallowNextClick) {
        swallowNextClick = false;
        e.preventDefault();
        e.stopPropagation();
      }
    }, true);

    // Capture phase: sees pointerdown even where bubble handlers stop
    // propagation, so classification is always based on the real target.
    document.addEventListener("pointerdown", function (e) {
      swallowNextClick = false;
      var kind = pointerTargetKind(e);
      if (isDraggable(kind) && isPrimary(e) && e.target && e.target.setPointerCapture) {
        try { e.target.setPointerCapture(e.pointerId); } catch (err) { /* ignore */ }
        // Suppress compatibility mouse events (single input path) and
        // text selection. Click still fires, so taps on bars/handles
        // keep working.
        e.preventDefault();
      }
      app.ports.onPointerDown.send(pointerPayload(e, kind));
    }, true);
    document.addEventListener("pointermove", function (e) {
      app.ports.onPointerMove.send(pointerPayload(e, pointerTargetKind(e)));
    }, true);
    document.addEventListener("pointerup", function (e) {
      app.ports.onPointerUp.send(pointerPayload(e, pointerTargetKind(e)));
    }, true);
    document.addEventListener("pointercancel", function (e) {
      app.ports.onPointerCancel.send(pointerPayload(e, pointerTargetKind(e)));
    }, true);
  }

  // ─── Attachment drag-drop (prompt input) ───────────────────────────
  //
  // Dropping files from the OS onto a session's input container stages
  // them as media attachments (same data-URI + 64 MiB cap as the file
  // picker's fs_read_file_data_uri). Drag events are captured at the
  // document level so the drop works even over the textarea (whose own
  // default would insert text). Only file drags (dataTransfer.types
  // contains "Files") are intercepted — plain text drops keep their
  // default textarea behavior, and disabled inputs ignore drops.
  var ATTACH_MAX = 64 * 1024 * 1024; // 64 MiB — matches the backend cap

  function installAttachmentDrop(app) {
    function zoneOf(e) {
      var t = e.target;
      if (!t || typeof t.closest !== "function") return null;
      if (t.closest(".input-disabled")) return null;
      var container = t.closest(".input-container");
      if (!container) return null;
      var panel = t.closest(".session-panel");
      if (!panel || !panel.dataset || !panel.dataset.session) return null;
      return { container: container, sessionId: panel.dataset.session };
    }

    function hasFiles(e) {
      var dt = e.dataTransfer;
      if (!dt) return false;
      if (dt.types) {
        for (var i = 0; i < dt.types.length; i++) {
          if (dt.types[i] === "Files") return true;
        }
        return false;
      }
      return !!(dt.files && dt.files.length);
    }

    document.addEventListener("dragenter", function (e) {
      var zone = zoneOf(e);
      if (!zone || !hasFiles(e)) return;
      e.preventDefault();
      var c = zone.container;
      c._dropDepth = (c._dropDepth || 0) + 1;
      c.classList.add("input-drop-active");
    }, true);

    document.addEventListener("dragover", function (e) {
      var zone = zoneOf(e);
      if (!zone || !hasFiles(e)) return;
      // Required: without preventDefault the browser won't allow drop.
      e.preventDefault();
    }, true);

    document.addEventListener("dragleave", function (e) {
      var zone = zoneOf(e);
      if (!zone) return;
      var c = zone.container;
      if (!c._dropDepth) return;
      c._dropDepth = Math.max(0, c._dropDepth - 1);
      if (c._dropDepth === 0) c.classList.remove("input-drop-active");
    }, true);

    document.addEventListener("drop", function (e) {
      var zone = zoneOf(e);
      if (!zone || !hasFiles(e)) return;
      e.preventDefault();
      var c = zone.container;
      c._dropDepth = 0;
      c.classList.remove("input-drop-active");

      var files = Array.prototype.slice.call(e.dataTransfer.files || []);
      if (files.length === 0) return;

      var accepted = [];
      var errors = [];
      var pending = files.length;
      function finish() {
        pending--;
        if (pending > 0) return;
        app.ports.onDroppedFiles.send({
          sessionId: zone.sessionId,
          files: accepted,
          errors: errors,
        });
      }

      files.forEach(function (file) {
        if (file.size > ATTACH_MAX) {
          var mb = Math.ceil(file.size / 1048576);
          errors.push(file.name + " (" + mb + " MiB) exceeds the 64 MiB limit");
          finish();
          return;
        }
        var reader = new FileReader();
        reader.onerror = function () {
          errors.push(file.name + ": could not be read");
          finish();
        };
        reader.onload = function () {
          if (typeof reader.result === "string") {
            accepted.push({ name: file.name, uri: reader.result });
          } else {
            errors.push(file.name + ": could not be read");
          }
          finish();
        };
        reader.readAsDataURL(file);
      });
    }, true);
  }

  // Wait for DOM + backend to be ready. __TAURI__ may be injected after
  // this script runs (Tauri webview), but in a plain browser it never
  // appears — so bound the wait, then fall back to the HTTP transport.
  // Preset Manager drag-to-reorder (HTML5 DnD): Firefox only starts a
  // drag when dragstart populates dataTransfer; Chromium/WebKit don't
  // require it. The handle carries the preset name so this stays
  // decoupled from Elm — Elm's own dragstart handler drives the state.
  document.addEventListener("dragstart", function (e) {
    var handle = e.target && e.target.closest && e.target.closest(".pm-drag-handle");
    if (!handle || !e.dataTransfer) return;
    try {
      e.dataTransfer.setData("text/plain", handle.getAttribute("data-preset") || "");
      e.dataTransfer.effectAllowed = "move";
    } catch (err) { /* ignore */ }
  });

  function waitForBackend(cb, attempts) {
    if (window.__TAURI__ && window.__TAURI__.core) {
      transport = tauriTransport();
      cb();
      return;
    }
    if (attempts <= 0) {
      transport = httpTransport();
      cb();
      return;
    }
    setTimeout(function () { waitForBackend(cb, attempts - 1); }, 50);
  }

  function ready(cb) {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", function () {
        waitForBackend(cb, 5); // up to ~250ms for __TAURI__ to appear
      });
    } else {
      waitForBackend(cb, 5);
    }
  }
  ready(init);
})();
