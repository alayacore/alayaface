// Model-config E2E probe: proves AlayaFace carries EVERY model.conf field
// through an edit+save.
//
// Why this exists as its own suite: the model editor writes the whole file and
// AlayaCore reads it back, so a field the client does not carry is a field
// deleted from the user's config file. Losing `reasoning-field` reads as "the
// REASONING window never appears" and losing `serial-tool-calls: true` as
// "tool calls overlapped again" — with no error anywhere. Three things are
// asserted here, in order:
//
//   1. the editor presents a control for every field, prefilled from what
//      fakecore's model-list sent (incl. an unset block and an absent key);
//   2. a value the codec cannot encode (unparsable provider JSON) blocks
//      Save instead of being dropped on save;
//   3. after Save, the model.conf AlayaFace wrote still carries every field
//      of BOTH entries — the one that was edited and the one that was not —
//      including `input-modalities`, whose EMPTY declaration (`[]`, on the
//      untouched entry) must stay a line and not decay into "not declared".
//
// Since AlayaCore v19 there is no model_sync payload to inspect: the preset's
// model.conf IS the thing the backend wrote and the core reads, so step 3
// parses that file.
import puppeteer from "puppeteer-core";
import { spawn } from "child_process";
import { mkdtempSync, rmSync, readFileSync } from "fs";
import { tmpdir } from "os";
import { join, resolve } from "path";
import { buildGoBinaries } from "./build-binaries.mjs";

const CHROME = process.env.CHROME || "/usr/bin/google-chrome";
// The repo root from THIS file, not from the working directory. These four
// scripts were written to be launched from e2e/ (which is what `make e2e`
// and CI do); resolving the root off the cwd instead means that running one
// from anywhere else points OUTSIDE the repo, and `buildGoBinaries` then
// creates that directory and builds into it — so the failure reads as
// "go.mod not found" in a stray tree instead of an obvious wrong path.
const ROOT = resolve(import.meta.dirname, "..");
const GO_DIR = join(ROOT, "src-go");
let FAKECORE, SERVER;
const STATIC = join(ROOT, "src-elm");

const home = mkdtempSync(join(tmpdir(), "alayaface-mc-"));
const port = 9231 + Math.floor(Math.random() * 200);
const env = { ...process.env, HOME: home };
console.log("HOME:", home, "port:", port);

// Built here rather than inherited from whichever script ran first: this
// suite asserts on the model.conf the backend writes, so it has to be THIS
// checkout's fakecore, not a stale binary left in bin/.
({ fakecore: FAKECORE, server: SERVER } = buildGoBinaries(ROOT));

const server = spawn(SERVER, ["--addr", `127.0.0.1:${port}`, "--static", STATIC, "--alayacore-bin", FAKECORE], { env, stdio: "inherit" });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const waitFor = async (fn, timeout = 15000, what = "") => {
  const start = Date.now();
  let last = null;
  for (;;) {
    try {
      const v = await fn();
      if (v) return v;
    } catch (e) {
      last = e;
    }
    if (Date.now() - start > timeout) {
      throw new Error("timeout waiting for " + (what || "condition") + (last ? " (last error: " + String(last.message).slice(0, 200) + ")" : ""));
    }
    await sleep(120);
  }
};

const MODEL_CONF_FILE = join(home, ".alayaface", "presets", "Simple", "model.conf");
const fieldId = (key) => `#model-editor-${key}-default`;
const valueOf = (key) =>
  page.evaluate((sel) => {
    const el = document.querySelector(sel);
    return el ? el.value : null;
  }, fieldId(key));

let page;

async function openDefaultModelsEditor() {
  await page.waitForSelector(".main-content", { timeout: 15000 });
  await page.$eval(".main-content", (el) => el.dispatchEvent(
    new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 30, clientY: 30 })));
  const menuClick = (label) => page.evaluate((text) => {
    const item = [...document.querySelectorAll(".global-menu-item")].find((el) => el.textContent.includes(text));
    if (!item) throw new Error("no menu item " + text);
    item.click();
  }, label);
  await waitFor(() => page.evaluate(() => [...document.querySelectorAll(".global-menu-item")].some((el) => el.textContent.includes("Preset Manager"))));
  await menuClick("Preset Manager");
  await waitFor(() => page.evaluate(() => !!document.querySelector(".pm-row")), 15000, "Preset Manager rows");

  // Simple → Edit → Models
  await page.evaluate(() => {
    const row = [...document.querySelectorAll(".pm-row")].find((r) => r.querySelector(".pm-name")?.textContent === "Simple");
    [...row.querySelectorAll("button")].find((b) => b.textContent === "Edit").click();
  });
  await waitFor(() => page.evaluate(() => document.body.textContent.includes("Edit Simple:")), 15000, "Edit Simple panel");
  await page.evaluate(() => {
    const rows = [...document.querySelectorAll(".pm-edit-row")];
    const btn = rows.flatMap((r) => [...r.querySelectorAll("button")]).find((b) => b.textContent.trim() === "Models");
    btn.click();
  });
  await waitFor(() => page.evaluate(() => !!document.querySelector("#model-selector-input-default")), 15000, "default-models list");
}

async function editModel(id) {
  await page.evaluate((rowId) => {
    const row = document.querySelector(`#model-selector-item-default-${rowId}`);
    if (!row) throw new Error("no model row " + rowId);
    [...row.querySelectorAll("button")].find((b) => b.textContent.trim() === "Edit").click();
  }, id);
  await waitFor(() => page.evaluate(() => !!document.querySelector("#model-editor-serial-tool-calls-default")), 15000, "model editor form");
}

// Save is disabled iff a field reports a problem.
const saveDisabled = () =>
  page.evaluate(() => {
    const b = [...document.querySelectorAll(".me-actions button")].find((x) => x.textContent.trim() === "Save");
    return b ? b.disabled : null;
  });

const errorLines = () =>
  page.evaluate(() => [...document.querySelectorAll(".me-field-error")].map((el) => el.textContent));

async function setField(key, value) {
  const sel = fieldId(key);
  const tag = await page.evaluate((s) => document.querySelector(s)?.tagName, sel);
  if (tag === "SELECT") {
    await page.select(sel, value);
  } else {
    // One input event carrying the whole string. Typing character by
    // character loses most of it: every keystroke makes Elm re-render and
    // re-assert the textarea's value, which clobbers whatever has not been
    // committed yet (observed as `{"thinking":` arriving as `{"`).
    await page.evaluate((s, v) => {
      const el = document.querySelector(s);
      const proto = el.tagName === "TEXTAREA" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, "value").set.call(el, v);
      el.dispatchEvent(new Event("input", { bubbles: true }));
    }, sel, value);
  }
  await waitFor(() => page.evaluate((s, v) => document.querySelector(s).value === v, sel, value), 10000, "field " + key + " to hold " + JSON.stringify(value))
    .catch(async (e) => {
      console.log("SETFIELD DIAG", key, JSON.stringify({
        want: value,
        got: await page.evaluate((s) => document.querySelector(s)?.value, sel),
        tag: await page.evaluate((s) => document.querySelector(s)?.tagName, sel),
      }));
      throw e;
    });
}

async function clickButton(text) {
  await page.evaluate((label) => {
    const b = [...document.querySelectorAll("button")].find((x) => x.textContent.trim() === label);
    if (!b) throw new Error("no button " + label);
    b.click();
  }, text);
}

// Parse the written model.conf into the per-entry objects the assertions
// below read. Values keep the types the core would parse: strings unquoted,
// true/false booleans, integers, JSON blocks as objects/arrays.
function readModelConf() {
  const text = readFileSync(MODEL_CONF_FILE, "utf8");
  return text
    .split("\n---\n")
    .map((block) => {
      const obj = {};
      for (const line of block.split("\n")) {
        const t = line.trim();
        if (!t || t.startsWith("#")) continue;
        const i = t.indexOf(":");
        if (i < 0) continue;
        const key = t.slice(0, i).trim();
        let value = t.slice(i + 1).trim();
        if (value.startsWith('"') && value.endsWith('"')) {
          value = value
            .slice(1, -1)
            .replace(/\\\\/g, "\\")
            .replace(/\\"/g, '"')
            .replace(/\\n/g, "\n")
            .replace(/\\r/g, "\r");
        } else if (value === "true") {
          value = true;
        } else if (value === "false") {
          value = false;
        } else if (/^-?\d+$/.test(value)) {
          value = parseInt(value, 10);
        } else if (value.startsWith("{") || value.startsWith("[")) {
          try { value = JSON.parse(value); } catch { /* leave the raw text */ }
        }
        obj[key] = value;
      }
      return obj;
    })
    .filter((obj) => Object.keys(obj).length > 0);
}

async function main() {
  await waitFor(async () => { try { await fetch(`http://127.0.0.1:${port}/rpc/list_presets`, { method: "POST" }); return true; } catch { return false; } });

  const browser = await puppeteer.launch({ executablePath: CHROME, headless: true, args: ["--no-sandbox", "--disable-gpu"] });
  page = await browser.newPage();
  await page.setViewport({ width: 1280, height: 900 });
  page.on("pageerror", (e) => console.log("[pageerror]", String(e).slice(0, 300)));
  await page.goto(`http://127.0.0.1:${port}/`, { waitUntil: "networkidle0", timeout: 20000 });

  await openDefaultModelsEditor();
  await waitFor(() => page.evaluate(() => !!document.querySelector("#model-selector-item-default-2")), 15000, "model row 2");
  await editModel(2);

  // ── 1. every field has a control, carrying what model-list sent ──
  const expected = {
    name: "fake-model-2",
    "protocol-type": "openai-chat-completions",
    "base-url": "http://localhost:11434/v1",
    "api-key": "fake",
    "model-id": "model-2",
    "context-limit": "16384",
    "max-tokens": "4096",
    "reasoning-field": "reasoning",
    "reasoning-0": "",
    "reasoning-1": '{"thinking":{"type":"enabled"}}',
    "reasoning-2": '{"thinking":{"type":"enabled"},"effort":"max"}',
    "serial-tool-calls": "true",
    "input-modalities": '["text"]',
  };
  for (const [key, want] of Object.entries(expected)) {
    const got = await waitFor(() => valueOf(key).then((v) => (v === want ? v : null)), 8000, "field " + key + " = " + JSON.stringify(want))
      .catch(() => valueOf(key));
    console.log(`field ${key}: ${JSON.stringify(got)}`);
    if (got !== want) throw new Error(`field ${key} = ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
  }
  const labels = await page.evaluate(() => [...document.querySelectorAll(".me-field-label")].map((el) => el.textContent));
  console.log("labels:", JSON.stringify(labels));
  if (labels.length !== Object.keys(expected).length) {
    throw new Error(`editor shows ${labels.length} fields, want ${Object.keys(expected).length}`);
  }

  // Thirteen fields need to scroll, and Save must stay reachable while doing so.
  const layout = await page.evaluate(() => {
    const f = document.querySelector(".me-fields");
    const a = document.querySelector(".me-actions");
    const card = document.querySelector(".overlay-card");
    if (!f || !a || !card) return null;
    const aRect = a.getBoundingClientRect(), cRect = card.getBoundingClientRect();
    return {
      overflow: f.scrollHeight > f.clientHeight,
      scrollable: getComputedStyle(f).overflowY === "auto",
      actionsVisible: aRect.bottom <= cRect.bottom + 1 && aRect.top >= cRect.top - 1,
    };
  });
  console.log("layout:", JSON.stringify(layout));
  if (!layout || !layout.scrollable || !layout.actionsVisible) throw new Error("model editor page clipped: " + JSON.stringify(layout));

  // ── 2. an unparsable provider block blocks Save, it does not vanish ──
  await setField("reasoning-1", '{"thinking":');
  if (!(await saveDisabled())) throw new Error("Save enabled with unparsable reasoning-1 JSON");
  const errs = await errorLines();
  console.log("field errors:", JSON.stringify(errs));
  if (!errs.some((e) => e.includes("reasoning-1") || e.includes("Reasoning"))) throw new Error("no reasoning-1 problem reported");
  await setField("reasoning-1", '{"thinking":{"type":"disabled"}}');
  if (await saveDisabled()) throw new Error("Save still disabled after fixing reasoning-1");

  // ── 2a. a modality AlayaCore would reject blocks Save ──
  // `vision` is the usual miss for `image`, and an unknown value is one the
  // core SKIPS the whole entry over — the model would be gone from model.conf
  // with the reason only in the CONFIG_MODEL_INVALID reply, after the fact.
  await setField("input-modalities", '["text","vision"]');
  if (!(await saveDisabled())) throw new Error("Save enabled with an unknown input-modalities value");
  const modalityErrs = await errorLines();
  console.log("modality errors:", JSON.stringify(modalityErrs));
  if (!modalityErrs.some((e) => e.includes("vision") && e.includes("image"))) {
    throw new Error("the input-modalities refusal does not name the bad value and the vocabulary: " + JSON.stringify(modalityErrs));
  }
  await setField("input-modalities", '["text"]');
  if (await saveDisabled()) throw new Error("Save still disabled after fixing input-modalities");

  // ── 2b. a required field blocks Save, because saving it deletes the model ──
  // AlayaCore's syncFromContent skips entries failing validateModel and then
  // writeConfigFile persists the SURVIVORS: an entry with no base-url is gone
  // from model.conf before the config-model-invalid reply arrives to say so. So the
  // refusal has to happen here, at Save, and the message has to say why —
  // "required" alone does not explain a blocked button.
  await setField("base-url", "");
  if (!(await saveDisabled())) throw new Error("Save enabled with an empty base-url (the entry would be deleted on sync)");
  const reqErrs = await errorLines();
  console.log("required-field errors:", JSON.stringify(reqErrs));
  if (!reqErrs.some((e) => e.includes("Base URL") && e.includes("model.conf"))) {
    throw new Error("the base-url refusal does not name the field and its consequence: " + JSON.stringify(reqErrs));
  }

  // Whitespace counts as empty because the ENCODER trims it: " " reaches
  // AlayaCore as "", so a client that only refused the literal "" would leave
  // this exact hole open.
  await setField("base-url", "   ");
  if (!(await saveDisabled())) throw new Error("Save enabled with a whitespace-only base-url");

  await setField("base-url", "http://localhost:11434/v1");
  if (await saveDisabled()) throw new Error("Save still disabled after restoring base-url");

  // `api-key` is required too, and the same reasoning applies: AlayaCore rejects
  // a keyless block at load, because every provider constructor refuses an empty
  // key. A model that loaded without one appeared in the selector and failed on
  // its first use, so the refusal has to happen at Save.
  await setField("api-key", "");
  if (!(await saveDisabled())) throw new Error("Save enabled with an empty api-key (the entry would be deleted on sync)");
  await setField("api-key", "fake");
  if (await saveDisabled()) throw new Error("Save still disabled after restoring api-key");

  // `name` is NOT required — validateModel does not test it. Refusing it would
  // block a save the core accepts and strand an entry whose base URL the user
  // only wants to fix. (A blank name's real cost is invisibility in the list,
  // and that is answered by ModelConfig.displayOf, asserted in ModelConfigTest.)
  await setField("name", "");
  if (await saveDisabled()) throw new Error("Save disabled for an empty name, which AlayaCore does not require");
  await setField("name", "fake-model-2");
  if (await saveDisabled()) throw new Error("Save still disabled after restoring name");

  // Edit the visible fields; everything else must survive untouched.
  await setField("name", "renamed-vllm");
  await setField("reasoning-field", "reasoning_content");
  await page.select(fieldId("serial-tool-calls"), "false");
  await waitFor(() => page.evaluate(() => document.querySelector("#model-editor-serial-tool-calls-default").value === "false"), 10000, "serial select to read false");
  await clickButton("Save");
  await waitFor(() => page.evaluate(() => !document.querySelector("#model-editor-name-default")), 10000, "editor to return to the list after Save");

  const title = await page.evaluate(() => {
    const row = document.querySelector("#model-selector-item-default-2");
    return row ? row.querySelector(".sel-page-item-name").textContent : null;
  });
  console.log("row 2 title after save:", title);
  if (title !== "renamed-vllm") throw new Error("edited name not in the list: " + title);

  // ── 3. save, then read the model.conf AlayaFace wrote ──
  // The Preset Manager overlay is still open underneath this one, so
  // `.card-close` is not unique: the LAST one is the model editor's (it
  // renders on top). Clicking the first closes the Preset Manager instead
  // and the sync prompt never appears.
  await page.evaluate(() => {
    const closes = [...document.querySelectorAll(".card-close")];
    closes[closes.length - 1].click();
  });
  await waitFor(() => page.evaluate(() => document.body.textContent.includes("Sync & Close")), 15000, "sync prompt");
  await clickButton("Sync & Close");
  const synced = await waitFor(() => {
    try { return readModelConf(); } catch { return null; }
  }, 15000, "the backend to write model.conf");
  console.log("written model.conf:", JSON.stringify(synced));

  const edited = synced.find((m) => m.name === "renamed-vllm");
  if (!edited) throw new Error("edited entry missing from model.conf");
  const untouched = synced.find((m) => m.name === "fake-model-1");
  if (!untouched) throw new Error("untouched entry missing from the sync payload");

  const check = (cond, msg) => { if (!cond) throw new Error(msg); };
  check(edited["reasoning-field"] === "reasoning_content", "edited reasoning-field lost");
  // AlayaCore's own writer omits a false serial-tool-calls (omitempty), and
  // absent reads back as false — so the assertion is "not written as true",
  // not "written as false".
  check(edited["serial-tool-calls"] === undefined, "serial-tool-calls was not omitted when false");
  check(edited["reasoning-1"] && edited["reasoning-1"].thinking.type === "disabled", "fixed reasoning-1 lost");
  check(edited["reasoning-2"] && edited["reasoning-2"].effort === "max", "untouched reasoning-2 lost");
  check(edited["context-limit"] === 16384 && edited["max-tokens"] === 4096, "untouched numeric limits lost");
  check(
    Array.isArray(edited["input-modalities"]) && edited["input-modalities"].join() === "text",
    "the modelled key input-modalities was deleted by the edit: " + JSON.stringify(edited["input-modalities"]),
  );
  check(untouched["serial-tool-calls"] === undefined, "serial-tool-calls not omitted for the untouched entry");
  // The distinction the field exists for: [] is a DECLARATION. Dropping the
  // line would read back as "not declared", i.e. every medium allowed — a
  // silent widening caused by an edit to a different entry.
  check(
    Array.isArray(untouched["input-modalities"]) && untouched["input-modalities"].length === 0,
    "an empty input-modalities declaration was dropped (the model is now declared as accepting media): " +
      JSON.stringify(untouched["input-modalities"]),
  );
  check(untouched["reasoning-field"] === undefined, "an empty reasoning-field was written for the untouched entry");
  console.log("ALL PASS");

  await browser.close();
}

main().catch((e) => { console.error("FAIL:", e.message); process.exitCode = 1; })
  .finally(() => { server.kill("SIGKILL"); setTimeout(() => rmSync(home, { recursive: true, force: true }), 500); });
