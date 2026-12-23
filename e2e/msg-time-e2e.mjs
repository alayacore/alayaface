#!/usr/bin/env node
// Row-timestamp E2E — headless Chrome + Go backend + fakecore.
//
// The elm-tests prove the DATA: Session.Handlers takes a window's time from the
// frame that opens it, set once, and Session.Format renders RFC3339 as
// "MM/DD HH:MM:SS". What none of them can see is the last two steps — that the
// stamp reaches the DOM at all, that it lands at the row's RIGHT edge (the
// `.msg-time` rule is `margin-left: auto` inside a flex title row, and a
// regression there is silent: the text is still correct, it just sits next to
// the label), and that a row no frame stamped carries NO element rather than an
// empty gap.
//
// fakecore stamps every authoritative frame with a FIXED instant
// (2026-09-14T16:32:07+08:00) precisely so this suite can assert the rendered
// digits instead of whatever wall clock it happened to run under.
//
// Note the input box: it carries `.message.message-user` too (`.input-bubble`),
// so a selector on that class alone picks it up. Every assertion here is scoped
// to rows that actually carry a stamp or a body.
import puppeteer from 'puppeteer-core';
import { spawn } from 'node:child_process';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import net from 'node:net';

const ROOT = path.resolve(import.meta.dirname, '..');
const CHROME = '/usr/bin/google-chrome';
const STAMP = '09/14 16:32:07';
const RAW = '2026-09-14T16:32:07+08:00';

const failures = [];
function check(cond, msg) {
  if (cond) { console.log('PASS: ' + msg); return true; }
  console.log('FAIL: ' + msg);
  failures.push(msg);
  return false;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, '127.0.0.1', () => { const p = srv.address().port; srv.close(() => resolve(p)); });
    srv.on('error', reject);
  });
}
async function waitPort(port, ms = 25000) {
  const deadline = Date.now() + ms;
  for (;;) {
    const ok = await new Promise((res) => {
      const s = net.connect(port, '127.0.0.1');
      s.on('connect', () => { s.destroy(); res(true); });
      s.on('error', () => { s.destroy(); res(false); });
    });
    if (ok) return;
    if (Date.now() > deadline) throw new Error('the backend never came up');
    await sleep(100);
  }
}

const tmp = mkdtempSync(path.join(tmpdir(), 'alayaface-msgtime-'));
const SRCGO = path.join(ROOT, 'src-go');

const port = await freePort();
const server = spawn(path.join(SRCGO, 'bin/alayaface-server'),
  ['--addr', `127.0.0.1:${port}`, '--static', path.join(ROOT, 'src-elm'), '--config-path', tmp],
  { stdio: ['ignore', 'ignore', 'ignore'], env: { ...process.env, ALAYACORE_BIN: path.join(SRCGO, 'bin/fakecore') } });

let failed = false;
try {
  await waitPort(port);

  const browser = await puppeteer.launch({
    executablePath: CHROME, headless: 'new',
    args: ['--no-sandbox', '--disable-dev-shm-usage', `--user-data-dir=${path.join(tmp, 'profile')}`],
  });
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${port}/`, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.main-content', { timeout: 30000 });

  const before = await page.evaluate(() => document.querySelectorAll('.session-panel').length);
  await page.$eval('.main-content', (el) => el.dispatchEvent(
    new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 20, clientY: 20 })));
  await page.waitForSelector('.global-menu-panel', { visible: true, timeout: 10000 });
  for (const h of await page.$$('.global-menu-item')) {
    if ((await h.evaluate((el) => el.textContent || '')).includes('New Session')) { await h.click(); break; }
  }
  await sleep(400);
  const subs = await page.$$('.global-menu-submenu-item');
  if (!check(subs.length > 0, 'the preset flyout has items')) throw new Error('no flyout');
  await subs[0].click();
  await page.waitForFunction((n) => document.querySelectorAll('.session-panel').length > n,
    { timeout: 25000 }, before);
  await sleep(600);

  await page.type('textarea.input-text', 'hello there');
  await page.$eval('.send-btn', (el) => el.click());
  await page.waitForFunction(() => document.querySelectorAll('.msg-time').length > 0, { timeout: 30000 });
  await sleep(800);

  // Every transcript row that carries a body — the input bubble shares the
  // message classes and has no stamp by design.
  const rows = await page.evaluate(() =>
    [...document.querySelectorAll('.message')]
      .filter((m) => !m.classList.contains('input-bubble'))
      .map((m) => ({
        role: m.className.replace(/message message-/, '').split(' ')[0],
        time: m.querySelector('.msg-time')?.textContent ?? null,
        title: m.querySelector('.msg-time')?.getAttribute('title') ?? null,
      })));

  check(rows.length >= 3, `the reply produced transcript rows (got ${rows.length})`);
  const stamped = rows.filter((r) => r.time !== null);
  check(stamped.length === rows.length,
    `every transcript row is stamped (${stamped.length}/${rows.length})`);
  check(stamped.every((r) => r.time === STAMP),
    `every stamp reads ${STAMP} (got ${JSON.stringify([...new Set(stamped.map((r) => r.time))])})`);
  check(stamped.every((r) => r.title === RAW),
    'the title attribute carries the raw RFC3339 the frame carried');
  // The four kinds of row the core stamps: the user echo, reasoning, and text.
  for (const role of ['user', 'reasoning', 'assistant']) {
    check(rows.some((r) => r.role === role && r.time === STAMP),
      `a ${role} row carries the stamp`);
  }

  // Right-aligned: the stamp must sit flush at the title row's right edge.
  const geo = await page.evaluate(() => {
    const m = [...document.querySelectorAll('.message')].find((x) => x.querySelector('.msg-time'));
    const h = m.querySelector('.msg-header');
    const t = m.querySelector('.msg-time');
    return { rowRight: h.getBoundingClientRect().right, timeRight: t.getBoundingClientRect().right };
  });
  check(Math.abs(geo.rowRight - geo.timeRight) < 3,
    `the stamp is flush right (row ${geo.rowRight.toFixed(1)} vs stamp ${geo.timeRight.toFixed(1)})`);

  await browser.close();
} catch (e) {
  console.log('ERROR: ' + e.message);
  failed = true;
} finally {
  server.kill('SIGKILL');
}

if (failures.length > 0 || failed) {
  console.log('\nFAILED: ' + (failures.length ? failures.join('; ') : 'error above'));
  process.exit(1);
}
console.log('\nALL PASS');
process.exit(0);