// e2e browser suite.
//
// Drives headless Chromium (Playwright) against a real Nexus server whose
// model backend is the controlled fake Bifrost (see services.mjs) and whose
// tools run against the controlled doc/searxng stubs. Verifies the complete
// tool-loop flow end-to-end through the real WebSocket UI:
//
//   1. bearer auth (401 without token, page with token)
//   2. model list (picker) and thread list
//   3. create / switch threads
//   4. text-only turn (streaming → completed)
//   5. stop during streaming (partial commit)
//   6. reconnect/replay: full tool history re-rendered after reload
//   7. http_fetch + web_search loops with typed tool cards
//   8. iteration-guard terminal rendering (max=2 instance)
//   9. byte-identical request prefixes turn-over-turn (fake records them)
//  10. mobile viewport: a second context gets an independent per-client
//      runtime (own selection, non-mirroring panels, reload restores its
//      own thread) with no horizontal overflow with tool cards
//  11. connection dot: red while the backend is down, green on reconnect
//  12. provider management end-to-end (multi-provider P5, in the
//      Settings view): create a provider in Settings, test its
//      connection (live model aliases), pin a thread to it THROUGH A
//      BOT (the only create shape), stream a turn, and hit the
//      delete/disable guard rails
//  13. utility branch (utility-titles §4.1 / utility-tags §3.1): the
//      model's two-line reply (line 1 title, line 2 tags) lands through
//      the auto path as sidebar chips — inert text nodes, <script>
//      payloads included — while a manual tags save freezes the set so
//      the racing model apply is refused by the both-provenance guard
//  14. bots (bots plan P1): create a bot in Settings (provider +
//      model + prompt template), start a thread FROM it at the
//      composer (type the draft, pick the bot, send — the send creates
//      the thread; the row subtitle leads with the bot name), and
//      delete the bot — the thread keeps its frozen pin and the
//      provenance name falls away
//  15. context monitoring & compaction (context-compaction plan):
//      live `#context-usage` pill + cache tooltip, manual `/compact <focus>`
//      with inline `<details>` divider, hostile-text + CoT isolation,
//      cache-compatible request-prefix preservation on the summarization call,
//      page-reload fidelity matching `GET /threads/<id>/state`, post-turn
//      auto-compaction (`.usage-pill.warn` → automatic checkpoint), and
//      reactive HTTP 400 overflow recovery
//
// Usage: node e2e/browser.spec.mjs   (see e2e/README.md)

import { spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium } from "playwright";
import { beamArgs, pgEnvFromUrl, resetDatabase as resetDb, seedPlugin } from "./lib.mjs";
import { startServices, REASONING_LONG_STEPS } from "./services.mjs";

const ROOT = new URL("..", import.meta.url).pathname;
const TOKEN = "e2e-token";
const E2E_USER = "e2e-admin";
const E2E_PASS = "e2e-admin-password";

/// Ensure a Playwright page/context has a valid session cookie for `origin`.
/// Completes `/setup` if the database has zero accounts, or signs in via
/// `/login` if an account already exists.
async function ensureLoggedIn(targetPage, origin) {
  await targetPage.goto(`${origin}/`);
  const path = new URL(targetPage.url()).pathname;
  if (path === "/setup") {
    await targetPage.fill("#username", E2E_USER);
    await targetPage.fill("#password", E2E_PASS);
    await targetPage.fill("#confirm_password", E2E_PASS);
    await Promise.all([
      targetPage.waitForURL((u) => new URL(u).pathname === "/"),
      targetPage.click('button[type="submit"]'),
    ]);
  } else if (path === "/login") {
    await targetPage.fill("#username", E2E_USER);
    await targetPage.fill("#password", E2E_PASS);
    await Promise.all([
      targetPage.waitForURL((u) => new URL(u).pathname === "/"),
      targetPage.click('button[type="submit"]'),
    ]);
  }
}
// The main instance's address — module-level so shared rig helpers (relayRig)
// reach it without threading a parameter (the guard instance uses its own).
const base = "http://127.0.0.1:18081";
const results = [];
let current = null;
// Hoisted so failure diagnostics (dumpPageState) can reach the live page.
let page = null;

// When organize's manual tags save landed (wall clock). The freeze test
// below needs the REAL save moment to prove it beat the held utility
// reply — observing it from that test instead would measure everything
// organize does in between (pin, archive, restore polls), not the save.
let manualSavedAt = 0;
// Every page the suite opens contributes here; the final test asserts it
// is empty. A pageerror means a shell script or the runtime threw in the
// browser — exactly the class of bug (an undefined function left behind
// by an edit) that per-test assertions can miss.
const pageErrors = [];
const track = (p) =>
  p.on("pageerror", (err) => {
    pageErrors.push(String(err));
    console.log(`  [pageerror] ${err}`);
  });

function test(name, fn) {
  current = { name, status: "pass", error: null, ms: 0 };
  const started = Date.now();
  return Promise.resolve()
    .then(fn)
    .then(() => {
      current.ms = Date.now() - started;
      results.push(current);
      console.log(`  ok  ${name} (${current.ms}ms)`);
    })
    .catch(async (err) => {
      current.status = "fail";
      current.error = String(err?.stack ?? err);
      current.ms = Date.now() - started;
      results.push(current);
      console.log(`FAIL  ${name}\n      ${current.error}`);
      await dumpPageState(name).catch(() => {});
    });
}

/// Failure diagnostics: the component lives in a shadow root, so dump its
/// HTML plus a screenshot — raw `document.body` shows only the host element.
async function dumpPageState(name) {
  if (!page) return;
  const shadow = await page
    .evaluate(() => {
      const host = document.querySelector("lustre-server-component");
      return host?.shadowRoot?.innerHTML ?? "(no shadow root)";
    })
    .catch(() => "(evaluate failed)");
  const probes = await page
    .evaluate(() => {
      const hosts = document.querySelectorAll("lustre-server-component").length;
      const sr = document.querySelector("lustre-server-component")?.shadowRoot;
      return {
        hosts,
        url: location.href,
        pickerOptions: sr?.querySelectorAll("#bot-picker option").length ?? -1,
        userTurns: sr?.querySelectorAll(".turn.user").length ?? -1,
        toolCards: sr?.querySelectorAll(".turn.tool").length ?? -1,
      };
    })
    .catch((e) => ({ error: String(e).slice(0, 100) }));
  const locatorCounts = {
    pickerOptions: await page.locator("#bot-picker option").count(),
    userTurns: await page.locator(".turn.user").count(),
    toolCards: await page.locator(".turn.tool").count(),
  };
  const dump = `--- page state after FAIL ${name} ---\nprobes=${JSON.stringify(probes)} locatorCounts=${JSON.stringify(locatorCounts)}\n${String(shadow).slice(0, 2000)}\n--- end ---`;
  console.log(dump);
  const shot = new URL(`./failure-${name.replace(/[^a-z0-9]+/gi, "-").slice(0, 40)}.png`, import.meta.url).pathname;
  await page.screenshot({ path: shot, fullPage: true }).catch(() => {});
}

function assert(cond, message) {
  if (!cond) throw new Error(`assert failed: ${message}`);
}

function eq(actual, expected, message) {
  if (actual !== expected) {
    throw new Error(`${message}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

/// The shared bot-channel rig (the relay smoke and the pane smoke):
/// two bots named `<prefix>Alpha`/`<prefix>Beta`, a parent thread FROM
/// Alpha, the `case:relay` send, and the channel discovered through
/// Alpha's committed receipt in the state dump (channels are absent
/// from `/threads` — the debug side channel is the scripting API),
/// polled until Beta's turn settles (message_count 3: system + authored
/// line + assistant answer). Returns the ids and a cleanup that deletes
/// CHILDREN FIRST — deleting a parent cascades its channel subtree (the
/// bot-channels Phase 1 FK + the transitive registry cleanup, by
/// design), so a channel deleted after its parent would 404. Cleanup
/// asserts every delete so a leak fails loudly; call it in a `finally`.
async function relayRig(prefix, note) {
  const headers = {
    authorization: `Bearer ${TOKEN}`,
    "content-type": "application/json",
  };
  const made = { bots: [], threads: [] };
  const mkBot = async (name) => {
    const res = await page.request.post(`${base}/bots`, {
      data: {
        name,
        provider: "fake",
        model: "smart",
        description: `${name} relay smoke`,
      },
      headers,
    });
    eq(res.status(), 201, `bot ${name} created`);
    const id = (await res.json()).id;
    made.bots.push(id);
    return id;
  };
  const cleanup = async () => {
    // CHILDREN FIRST (the reversed list): a parent delete would cascade
    // its channel silently — this way the channel's own 204 is asserted.
    for (const id of [...made.threads].reverse()) {
      eq(
        (await page.request.delete(`${base}/threads/${id}`, { headers })).status(),
        204,
        `thread ${id} deleted`,
      );
    }
    for (const id of made.bots) {
      eq(
        (await page.request.delete(`${base}/bots/${id}`, { headers })).status(),
        204,
        `bot ${id} deleted`,
      );
    }
  };

  // The rig owns its own failure cleanup, and BOTH bot creations live
  // inside the protected block: a failed Beta create must not leak the
  // already-created Alpha bot into the shared world of later tests
  // (the caller's try/finally covers only the caller's own body).
  try {
    const alphaId = await mkBot(`${prefix}Alpha`);
    const betaId = await mkBot(`${prefix}Beta`);
    // A thread FROM Alpha (the shared orchestration re-validates the
    // alias against the fake gateway's live list).
    const created = await page.request.post(`${base}/threads`, {
      data: { bot: alphaId },
      headers,
    });
    eq(created.status(), 201, "thread from bot created");
    const alphaThread = (await created.json()).id;
    made.threads.push(alphaThread);

    // Relay: the scripted scenario emits bot_message(to: "<prefix>Beta",
    // text: the note) — the target is everything before the `|`, so names
    // with spaces stay addressable — then answers after the receipt.
    const sent = await page.request.post(`${base}/threads/${alphaThread}/send`, {
      data: { text: `case:relay ${prefix}Beta|${note}` },
      headers,
    });
    eq(sent.status(), 202, "send accepted");

    const betaThread = await poll(
      async () => {
        const state = await (
          await page.request.get(`${base}/threads/${alphaThread}/state`, { headers })
        ).json();
        const receipt = (state.messages ?? []).find(
          (m) =>
            m.role === "tool" &&
            String(m.content).includes(`delivered to ${prefix}Beta in thread`),
        );
        return /thread (s\d+)/.exec(receipt?.content ?? "")?.[1] ?? null;
      },
      { timeout: 30_000, interval: 500, message: "delivery receipt lands" },
    );
    const settled = await poll(
      async () => {
        const state = await (
          await page.request.get(`${base}/threads/${betaThread}/state`, { headers })
        ).json();
        return state.status?.streaming === false &&
          (state.status?.message_count ?? 0) >= 3
          ? state
          : null;
      },
      { timeout: 30_000, interval: 500, message: "Beta DM turn completes" },
    );
    // The channel joins cleanup BEFORE the parent: the reversed delete
    // asserts its own 204 (a parent delete would cascade it silently).
    made.threads.push(betaThread);

    return { betaId, alphaThread, betaThread, settled, note, cleanup };
  } catch (err) {
    await cleanup();
    throw err;
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/// Poll a locator-based predicate. Raw `document.*` queries cannot pierce
/// the component's shadow root; Playwright locators can — so every DOM
/// predicate in this suite goes through locators.
async function poll(fn, { timeout = 30_000, interval = 250, message = "poll" } = {}) {
  const deadline = Date.now() + timeout;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const value = await fn();
      if (value) return value;
    } catch (err) {
      lastErr = err;
    }
    await new Promise((r) => setTimeout(r, interval));
  }
  throw new Error(`poll timeout: ${message}${lastErr ? ` (last error: ${lastErr.message})` : ""}`);
}

async function waitHealthy(port, nexus = null, timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const dead =
      nexus?.child &&
      (nexus.child.exitCode !== null || nexus.child.signalCode !== null);
    if (dead) {
      const how = nexus.child.signalCode ?? `code ${nexus.child.exitCode}`;
      const logs = nexus.log ? `\n--- nexus :${port} logs ---\n${nexus.log()}\n--- end ---` : "";
      throw new Error(`nexus on :${port} exited prematurely (${how})${logs}`);
    }
    try {
      const res = await fetch(`http://127.0.0.1:${port}/healthz`);
      if (res.ok) return;
    } catch {
      /* not up yet */
    }
    await new Promise((r) => setTimeout(r, 300));
  }
  const logs = nexus?.log ? `\n--- nexus :${port} logs ---\n${nexus.log()}\n--- end ---` : "";
  throw new Error(`nexus on :${port} never became healthy${logs}`);
}

const ENC_KEY = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
const DATABASE_URL = process.env.E2E_DATABASE_URL ?? "postgres://nexus@127.0.0.1:5433/nexus";

/// Reset the shared e2e database so the suite starts from nothing —
/// reruns and interleaved integration runs must not leave threads
/// (breaking the empty-list assertions) or extra providers (the create
/// panel auto-targets the FIRST enabled provider by name, and e.g. an
/// integration run's "bifrost" would sort before this suite's "fake").
/// Requires `psql` next to the (already mandatory) Postgres.
const resetDatabase = () => resetDb(DATABASE_URL);

/// A bot over the API, uniquely named (bot names are case-insensitively
/// unique). Keyless "fake" provider, the given model alias. Returns the
/// bot id.
// `origin` defaults to the main instance; pass another instance's base
// (e.g. guardBase) when the bot must exist in THAT instance's in-memory
// bot registry — registries are boot-loaded per server and never sync.
async function createBot(model, nameHint = "e2e-bot", origin = base, extra = {}) {
  const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
  const res = await page.request.post(`${origin}/bots`, {
    data: {
      name: `${nameHint}-${Date.now()}-${Math.floor(Math.random() * 1e6)}`,
      provider: "fake",
      model,
      ...extra,
    },
    headers,
  });
  // The body names the refused registry ("provider/bot registry
  // unavailable") — a bare status code can't tell a wedged bot registry
  // from a provider lookup failure.
  const body = res.status() === 201 ? "" : ` — ${(await res.text()).slice(0, 300)}`;
  eq(res.status(), 201, `bot created (POST ${origin}/bots)${body}`);
  return (await res.json()).id;
}

/// A thread born the only way threads are born now — from a bot. Makes
/// the bot (see createBot), then POSTs the thread. Returns
/// `{ botId, thread }` for cleanup and identity assertions.
async function createBotThread(model, nameHint = "e2e-bot", extra = {}) {
  const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
  const botId = await createBot(model, nameHint, base, extra);
  const res = await page.request.post(`${base}/threads`, {
    data: { bot: botId },
    headers,
  });
  eq(res.status(), 201, "thread from bot created");
  return { botId, thread: await res.json() };
}

/// Seed (or re-point) the suite's keyless provider. The provider table is
/// the only provider source since the P3 hard cut — nexus reads no
/// BIFROST_* env anymore — so the fake endpoint has to be a row first.
/// dev_seed is idempotent by name and re-points base_url when the fake's
/// port changed between runs.
function seedProvider(bifrostPort) {
  const env = {
    ...process.env,
    DATABASE_URL,
    NEXUS_ENCRYPTION_KEY: ENC_KEY,
    NEXUS_SEED_PROVIDER_NAME: "fake",
    NEXUS_SEED_PROVIDER_BASE_URL: `http://127.0.0.1:${bifrostPort}/v1`,
    // A NEXUS_SEED_PROVIDER_API_KEY in the CALLER's shell would key
    // the seeded provider and break the suite's keyless pins — strip it.
    NEXUS_SEED_PROVIDER_API_KEY: "",
  };
  return new Promise((resolve, reject) => {
    const child = spawn("gleam", ["run", "-m", "nexus/dev_seed"], {
      cwd: ROOT,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("exit", (code) =>
      code === 0
        ? resolve()
        : reject(new Error(`dev_seed failed (${code}):\n${out}`)),
    );
  });
}

function startNexus({ port, maxToolIterations, workspaceRoot }) {
  const env = {
    ...process.env,
    NEXUS_ENCRYPTION_KEY: ENC_KEY,
    NEXUS_HTTP_BIND: "127.0.0.1",
    NEXUS_HTTP_PORT: String(port),
    NEXUS_UI_TOKEN: TOKEN,
    NEXUS_MAX_TOOL_ITERATIONS: String(maxToolIterations),
    // The web_fetch target is a loopback service under our control.
    NEXUS_HTTP_FETCH_ALLOW_PRIVATE: "true",
    // Hard cut: blank legacy plugin env vars so a caller's shell exports
    // (treated as unset when blank) cannot survive the spread and fail boot.
    NEXUS_PLUGINS: "",
    NEXUS_SEARXNG_BASE_URL: "",
    NEXUS_SEARXNG_TOKEN: "",
    NEXUS_SYSTEM_PROMPT:
      "You are nexus under e2e test. Follow the case: markers exactly.",
    ...pgEnvFromUrl(DATABASE_URL),
    // Set only for the pairing-pane instance (tui-pairing Phase C): the
    // main instances deliberately have NO root, so their threads carry
    // no env tools and the byte-prefix envelopes stay as captured. The
    // empty-string override matters: a caller's exported
    // NEXUS_WORKSPACE_ROOT would survive the spread and silently env-up
    // every instance (config treats "" as unset).
    NEXUS_WORKSPACE_ROOT: workspaceRoot ?? "",
  };
  const child = spawn("erl", beamArgs(ROOT), {
    cwd: ROOT,
    env,
    stdio: ["ignore", "pipe", "pipe"],
    detached: true,
  });
  const log = [];
  const collect = (stream) => {
    stream.on("data", (d) => log.push(d.toString()));
  };
  collect(child.stdout);
  collect(child.stderr);
  return { child, log: () => log.join(""), stop: () => killTree(child) };
}

function killTree(child) {
  return new Promise((done) => {
    child.on("exit", () => done());
    try {
      process.kill(-child.pid, "SIGTERM");
    } catch {
      try { child.kill("SIGTERM"); } catch { /* already gone */ }
    }
    setTimeout(done, 3000);
  });
}

async function connected(page) {
  await page.waitForSelector("#status.live", { timeout: 15_000 });
}

// Settings-view navigation (the header toggle swaps the main area):
// every transition ASSERTS arrival, so a wrong-view divergence fails
// here with a clear message instead of as a confusing poll timeout on
// a chat-only (or settings-only) selector further down.
async function settingsOpen(page) {
  return (await page.locator("#layout.settings-mode").count()) === 1;
}

async function openSettings(page) {
  if (await settingsOpen(page)) return;
  await page.click("#settings");
  await poll(() => settingsOpen(page), {
    timeout: 10_000,
    message: "settings view open",
  });
}

async function backToChat(page) {
  if (!(await settingsOpen(page))) return;
  await page.click("#settings");
  await poll(async () => !(await settingsOpen(page)), {
    timeout: 10_000,
    message: "chat view restored",
  });
}

// Switch the settings page's left tab rail (Bots / Providers). Idempotent:
// clicking the already-active tab is harmless (the sections swap
// visibility; both stay mounted). Bots is the default after any page
// load once providers exist, so provider flows switch to Providers.
async function settingsTab(page, name) {
  await page.click(`#tab-${name}`);
  await poll(
    async () => await page.locator(`#${name}-panel`).isVisible(),
    { timeout: 10_000, message: `${name} tab open` },
  );
}

// The per-client selection mirror (`#layout[data-selected]`, persisted
// client-side by the page shell and re-supplied on the /ws route).
async function selectedId(p) {
  return await p.locator("#layout").evaluate((el) => el.getAttribute("data-selected") || "");
}

/// Reveal a thread row's controls before driving them (Wave 3 F9): hover
/// deliberately keeps row height stable and does NOT reveal `.row-controls`;
/// controls reveal when the row is selected or keyboard-focused.
async function revealRowControls(row) {
  const controls = row.locator(".row-controls");
  if (await controls.isVisible()) return;
  await row.locator(".thread-main").focus();
  await poll(async () => await controls.isVisible(), {
    timeout: 5000,
    message: "row controls revealed by focus",
  });
}

/// Reveal a thread row's secondary overflow menu (`More`: Tags, Delete).
async function openRowMenu(row) {
  await revealRowControls(row);
  const menu = row.locator(".row-menu");
  if (await menu.isVisible()) return;
  await row.getByRole("button", { name: /^More actions for / }).click();
  await poll(async () => await menu.isVisible(), {
    timeout: 5000,
    message: "row overflow menu opened",
  });
}

/// Walk real Tab presses from the sidebar's last pre-list control and
/// return once `row`'s select button holds focus, reporting the trail.
/// `focus()` is deliberately avoided: it proves nothing about the order,
/// so a control dropping out of the tab order would pass unnoticed.
async function tab_to_row_main(page, row) {
  await page.locator("#tag-filter").focus();
  const want = row.locator(".thread-main");
  for (let i = 0; i < 40; i++) {
    await page.keyboard.press("Tab");
    const hit = await want.evaluate((el) => el === document.activeElement || el.getRootNode().activeElement === el).catch(() => false);
    if (hit) return true;
  }
  return false;
}

async function sendAndWaitIdle(page, text) {
  await page.fill("#input", text);
  const before = await page.$$eval(".turn.user", (els) => els.length);
  await page.press("#input", "Enter");
  // The user bubble arriving proves the turn started; the Send button
  // re-enabling proves it ended (done / stopped / failed).
  await poll(
    async () => (await page.locator(".turn.user").count()) > before,
    { timeout: 15_000, message: "user bubble after send" },
  );
  await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
    timeout: 120_000,
    message: "send re-enabled after turn",
  });
}

/// Snapshot the chronological order of rendered turns in `#log .conversation`
/// for inline compaction divider placement assertions.
async function turnOrder(p) {
  return await p.locator("#log .conversation > .turn").evaluateAll((els) =>
    els.map((el) => {
      const cls = el.classList;
      let kind = "other";
      if (cls.contains("compaction")) kind = "compaction";
      else if (cls.contains("user")) kind = "user";
      else if (cls.contains("assistant")) kind = "assistant";
      return { kind, text: (el.textContent ?? "").trim().slice(0, 60) };
    }),
  );
}

// Split a serialized request body at the messages/stream boundary: the
// messages array must grow by suffix only, and the envelope after it must
// stay byte-identical (model, stream, tools, tool_choice).
function bodyParts(body) {
  const idx = body.indexOf(',"stream"');
  if (idx < 0) throw new Error(`request body has no stream marker: ${body.slice(0, 120)}`);
  return { messages: body.slice(0, idx), envelope: body.slice(idx) };
}

/// The one documented, generation-side envelope delta carried by
/// utility-title branch requests (utility.gleam `utility_token_cap`, plan
/// §4.1): it caps the completion and never tokenizes into the prompt, so
/// the prompt-cache prefix is untouched — but it IS an envelope byte
/// change, so the strict suffix-only rule below does not apply to it.
const UTILITY_DELTA = ',"max_completion_tokens":512';

function extendsRequest(prevBody, nextBody) {
  const prev = bodyParts(prevBody);
  const next = bodyParts(nextBody);
  // Appending messages inserts before the messages array's closing bracket,
  // so the byte-prefix property is: everything except that `]` reappears
  // verbatim at the head of the next request, and the envelope after it is
  // unchanged.
  return (
    next.messages.startsWith(prev.messages.slice(0, -1)) &&
    next.envelope === prev.envelope
  );
}

// ---------------------------------------------------------------------------

async function main() {
  console.log("starting controlled services…");
  const services = await startServices();
  const guardPort = 18082;
  await resetDatabase();
  await seedProvider(services.bifrostPort);
  await seedPlugin(DATABASE_URL, "searxng", {
    base_url: `http://127.0.0.1:${services.searxPort}`,
  });
  const main = startNexus({ port: 18081, maxToolIterations: 8 });
  let guard = startNexus({ port: guardPort, maxToolIterations: 2 });
  const guardBase = `http://127.0.0.1:${guardPort}`;
  // The pairing-pane instance (tui-pairing Phase C): its own
  // NEXUS_WORKSPACE_ROOT — the mint surface needs an env-carrying
  // thread (a roster row to re-derive), and the main instances must
  // keep their env-less default toolsets for the byte-prefix pins.
  const pairPort = 18083;
  const pair = startNexus({
    port: pairPort,
    maxToolIterations: 8,
    workspaceRoot: mkdtempSync(join(tmpdir(), "nexus-e2e-pair-")),
  });
  const pairBase = `http://127.0.0.1:${pairPort}`;

  let browser = null;
  let exitCode = 0;
  try {
    await waitHealthy(18081, main);
    await waitHealthy(guardPort, guard);
    await waitHealthy(pairPort, pair);
    console.log("nexus up; launching chromium…");
    browser = await chromium.launch({
      headless: true,
      args: ["--no-sandbox", "--disable-dev-shm-usage"],
      // On NixOS (e2e/playwright.nix) the browser is nixpkgs' Chromium.
      executablePath: process.env.NIX_PLAYWRIGHT_CHROMIUM || undefined,
    });
    const context = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    page = await context.newPage();
    track(page);
    page.on("console", (msg) => {
      if (["error", "warning"].includes(msg.type())) {
        console.log(`  [console.${msg.type()}] ${msg.text().slice(0, 200)}`);
      }
    });

    // -- 1. auth ------------------------------------------------------------
    await test("auth: unauthenticated / redirects to /setup; API is 401", async () => {
      const res = await page.request.get(base + "/", { maxRedirects: 0 });
      eq(res.status(), 303, "unauthenticated browser status");
      eq(res.headers()["location"], "/setup", "redirects to /setup");
      const api = await page.request.get(base + "/threads");
      eq(api.status(), 401, "unauthenticated API status");
    });
    await test("auth: /setup creates admin, sets cookie, /logout and /login roundtrip", async () => {
      await ensureLoggedIn(page, base);
      await connected(page);
      assert(!page.url().includes("token="), "no ?token= in browser URL");
      // /setup is now permanently closed.
      const closed = await page.request.get(`${base}/setup`, { maxRedirects: 0 });
      eq(closed.status(), 303, "/setup closed after first admin");
      eq(closed.headers()["location"], "/login", "/setup redirects to /login");
      // Sign out via Settings -> Account -> Sign out, then sign back in via /login.
      await page.click("#settings");
      await page.click("#tab-account");
      await Promise.all([
        page.waitForURL((u) => new URL(u).pathname === "/login"),
        page.click("#account-logout"),
      ]);
      await page.fill("#username", E2E_USER);
      await page.fill("#password", E2E_PASS);
      await Promise.all([
        page.waitForURL((u) => new URL(u).pathname === "/"),
        page.click('button[type="submit"]'),
      ]);
      await connected(page);
    });
    await test("auth: thread create requires a bot (no token → 401)", async () => {
      // Run the unauthenticated / invalid-token checks in a cookie-free
      // context so the session cookie minted above is not attached.
      const anonCtx = await browser.newContext();
      try {
        const noToken = await anonCtx.request.post(`${base}/threads`, {
          data: { provider: "fake", model: "smart" },
        });
        eq(noToken.status(), 401, "no token → 401");
        const denied = await anonCtx.request.post(`${base}/threads`, {
          data: { provider: "fake", model: "smart" },
          headers: { authorization: "Bearer wrong" },
        });
        eq(denied.status(), 401, "wrong token → 401");
      } finally {
        await anonCtx.close();
      }
      const shape = await page.request.post(`${base}/threads`, {
        data: { provider: "fake", model: "smart" },
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(shape.status(), 400, "provider/model shape is gone");
      const body = await shape.json();
      assert(
        body.error.includes("threads require a bot"),
        `bot-required error: ${JSON.stringify(body)}`,
      );
      // The live shape: {"bot": id} — and unknown bots still refuse.
      const botId = await createBot("smart", "auth-bot");
      const ok = await page.request.post(`${base}/threads`, {
        data: { bot: botId },
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(ok.status(), 201, "bot shape creates");
      const created = await ok.json();
      const unknown = await page.request.post(`${base}/threads`, {
        data: { bot: "b-nope" },
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(unknown.status(), 400, "unknown bot refused");
      // Leave no rows behind: the next test asserts an empty thread list.
      const gone = await page.request.delete(`${base}/threads/${created.id}`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(gone.status(), 204, "created thread cleaned up");
      const botGone = await page.request.delete(`${base}/bots/${botId}`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(botGone.status(), 204, "created bot cleaned up");
    });

    // -- 2. page load: shell, websocket, empty thread list ----------------
    await test("page: loads, connects websocket, composes against nothing", async () => {
      await page.goto(`${base}/`);
      await connected(page);
      // The create panel is GONE: threads are bot-only, and the bot is
      // picked beside the composer in compose-new mode.
      eq(await page.locator("#create-panel").count(), 0, "no create panel");
      eq(await page.locator("#thread-list .thread-main").count(), 0, "no threads yet");
      // No bots exist yet: the composer stands down entirely and the
      // muted hint points at Settings.
      assert(
        (await page.getAttribute("#input", "disabled")) !== null,
        "composer disabled without bots",
      );
      assert(
        (await page.getAttribute("#send", "disabled")) !== null,
        "send disabled without bots",
      );
      await poll(
        async () =>
          (await page.locator("#log .note").textContent()).includes(
            "No bots yet",
          ),
        { timeout: 15_000, message: "botless empty-state note" },
      );
    });

    // -- 3. bot-created threads + switch ------------------------------------
    await test("threads: create from bots and switch back", async () => {
      // Threads are born ONLY from bots now, and the UI's compose-new
      // flow creates on first send — so this test drives the API shape
      // (empty threads, no first message yet) to set up the rows the
      // later organize/turn tests expect, and the compose-send flow
      // itself is exercised end-to-end in the bots test below.
      const headers = { authorization: `Bearer ${TOKEN}` };
      const smartMade = await createBotThread("smart", "smart-bot", {
        tools: ["web_fetch", "searxng__search"],
      });
      const fastMade = await createBotThread("fast", "fast-bot");
      const smart = smartMade.thread;
      const fast = fastMade.thread;
      // API creates broadcast nothing (empty threads carry no metadata
      // events), so the sidebar learns them on the next connect.
      await page.reload();
      await connected(page);
      await poll(
        async () => (await page.locator("#thread-list .thread-main").count()) === 2,
        { timeout: 15_000, message: "both threads appear" },
      );
      const labels = await page.$$eval("#thread-list .thread-main", (els) => els.map((e) => e.textContent));
      // #107: untitled rows read "Untitled thread" — the alias fallback
      // left the chrome with the provider/model subtitle. The rows are
      // indistinguishable by label now, so the switch-back below targets
      // the thread id from the API.
      assert(labels.some((l) => l.includes("Untitled thread")), `new thread label: ${labels}`);
      const currentLabels = await page.$$eval(
        "#thread-list .thread-main[aria-current='true']",
        (els) => els.map((e) => e.textContent),
      );
      eq(currentLabels.length, 1, "exactly one current thread");
      assert(currentLabels[0].includes("Untitled thread"), `current is a new thread: ${currentLabels}`);
      // Switch back to the smart thread (match by thread id rather than
      // DOM position — the rows are otherwise identical).
      const smartMain = page.locator(
        `#thread-list .thread-row[data-thread-id="${smart.id}"] .thread-main`,
      );
      await smartMain.click();
      // `#model` reads "Untitled thread" for EITHER untitled row — it
      // cannot prove the switch landed — so the row's own aria-current
      // is the poll target.
      await poll(
        async () => (await smartMain.getAttribute("aria-current")) === "true",
        { timeout: 15_000, message: "smart thread current again" },
      );
      // ui-polish F8 + #107: the header context is the thread's TITLE —
      // "Untitled thread" until the first message auto-titles it. The
      // real title is asserted in the organize test after its rename.
      eq(
        await page.locator("#model").textContent(),
        "Untitled thread",
        "header title placeholder",
      );
      // The bots stay for the later compose-send tests (they are
      // cleaned up with the whole world by resetDatabase).
      void fastMade;
      void headers;
    });

    // -- 3b. thread organization --------------------------------------------
    await test("organize: auto-title, rename, tags, pin, filter, archive, delete", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      const threads = async (query = "") =>
        (await (await page.request.get(`${base}/threads${query}`, { headers })).json()).threads;
      const byModel = async (m, query = "") =>
        (await threads(query)).find((s) => s.model === m);
      const smart = await byModel("smart");
      const fast = await byModel("fast");
      const smartRow = page.locator(`.thread-row[data-thread-id="${smart.id}"]`);
      const fastRow = page.locator(`.thread-row[data-thread-id="${fast.id}"]`);

      // Sidebar density & hover stability (Wave 3 F9): an unselected row
      // keeps its controls hidden both at rest AND on pointer hover (0px
      // vertical reflow jitter as you sweep across rows), revealing them on
      // selection or keyboard focus (`:focus-within`).
      {
        const controls = fastRow.locator(".row-controls");
        await page.mouse.move(0, 0);
        eq(await controls.isVisible(), false, "unselected row hides its controls");
        const boxBefore = await fastRow.boundingBox();
        await fastRow.hover();
        eq(await controls.isVisible(), false, "hover does not pop row controls");
        const boxAfter = await fastRow.boundingBox();
        eq(
          Math.round(boxAfter.height),
          Math.round(boxBefore.height),
          "hover keeps row height stable (0px reflow)",
        );
        // Keyboard path: real sequential Tab navigation, not `focus()`.
        await page.mouse.move(0, 0); // leave the list: no hover help
        const reached = await tab_to_row_main(page, fastRow);
        assert(
          reached,
          "Tab navigation reached the unselected row's select button",
        );
        await poll(async () => await controls.isVisible(), {
          timeout: 5000,
          message: "keyboard focus reveals the row controls",
        });
        // And it is the *focus* that did it: leaving the row hides them
        // again, with the pointer still off the list.
        await page.locator("#new-thread").focus();
        await poll(async () => !(await controls.isVisible()), {
          timeout: 5000,
          message: "controls hide again once focus leaves the row",
        });
      }

      // Hold the first utility-branch reply on a deterministic gate so the
      // manual rename + tags save below is guaranteed to land before the
      // utility reply completes (staged for the freeze test right after).
      services.armGate("utility:first");

      // Auto-title: the row title becomes the collapsed first message.
      await sendAndWaitIdle(page, "hello   organize world");
      let s = await byModel("smart");
      eq(s.title, "hello organize world", "auto title in API");
      eq(s.title_source, "auto", "auto title source");
      await poll(
        async () =>
          (await smartRow.locator(".thread-title").textContent()).includes(
            "hello organize world",
          ),
        { timeout: 10_000, message: "auto title in row" },
      );

      // Manual rename through the inline editor pins the title.
      await revealRowControls(smartRow);
      await smartRow
        .getByRole("button", { name: "Rename hello organize world", exact: true })
        .click();
      await smartRow.locator('input[name="title"]').fill("Renamed thread");
      await smartRow
        .locator(".inline-editor:not([hidden])")
        .getByRole("button", { name: "Save", exact: true })
        .click();
      await poll(
        async () =>
          (await smartRow.locator(".thread-title").textContent()).includes(
            "Renamed thread",
          ),
        { timeout: 10_000, message: "renamed row" },
      );
      s = await byModel("smart");
      eq(s.title, "Renamed thread", "manual title in API");
      eq(s.title_source, "manual", "manual title source");
      // ui-polish F8: the header context follows the thread's title, not
      // just the alias fallback.
      await poll(
        () =>
          page
            .locator("#model")
            .evaluate((el) => el.textContent === "Renamed thread"),
        { timeout: 10_000, message: "header shows the thread title" },
      );

      // Tags through the overflow menu + inline editor render as chips.
      await openRowMenu(smartRow);
      await smartRow
        .getByRole("button", { name: "Edit tags for Renamed thread", exact: true })
        .click();
      // Regression check: the open editor (input + Save + Cancel) must fit
      // inside the sidebar — the input shrinks (flex/min-width) instead of
      // pushing the buttons past the border.
      {
        const sidebarBox = await page.locator("#sidebar").boundingBox();
        const saveBox = await smartRow
          .locator(".inline-editor:not([hidden])")
          .getByRole("button", { name: "Save", exact: true })
          .boundingBox();
        assert(
          saveBox && saveBox.x + saveBox.width <= sidebarBox.x + sidebarBox.width + 1,
          `save button inside sidebar: save right ${saveBox?.x + saveBox?.width}, sidebar right ${sidebarBox.x + sidebarBox.width}`,
        );
      }
      await smartRow.locator('input[name="tags"]').fill("ops, infra");
      await smartRow
        .locator(".inline-editor:not([hidden])")
        .getByRole("button", { name: "Save", exact: true })
        .click();
      await poll(async () => (await smartRow.locator(".tag-chip").count()) === 2, {
        timeout: 10_000,
        message: "two tag chips",
      });
      // Freeze-race premise saved: the utility reply for this thread's
      // first exchange is still held at the `"utility:first"` gate, so
      // this is the moment the manual columns flipped while the apply was
      // in flight. Release the gate right away so the held SSE stream does
      // not sit idle across archive/restore/delete below; completion still
      // strictly post-dates `manualSavedAt`, which the freeze test asserts.
      manualSavedAt = Date.now();
      services.releaseGate("utility:first");

      // Chip click filters the list; the clear button brings rows back.
      await smartRow.locator(".tag-chip", { hasText: "ops" }).first().click();
      await poll(
        async () => {
          const n = await fastRow.count();
          return n === 0 || !(await fastRow.isVisible());
        },
        { timeout: 10_000, message: "non-matching row filtered out" },
      );
      await page.locator("#filter-clear").click();
      await poll(async () => await fastRow.isVisible(), {
        timeout: 10_000,
        message: "row back after clearing the filter",
      });

      // Pin: the row moves into the global pinned section.
      await revealRowControls(smartRow);
      await smartRow
        .getByRole("button", { name: "Pin Renamed thread", exact: true })
        .click();
      await poll(
        async () => {
          const pinned = page.locator(".pinned-group .thread-row");
          return (
            (await pinned.count()) === 1 &&
            (await pinned.first().getAttribute("data-thread-id")) === smart.id
          );
        },
        { timeout: 10_000, message: "pinned section" },
      );

      // Archive: the row soft-hides; the Undo banner appears; the toggle
      // reveals the archived row; Restore works.
      await revealRowControls(smartRow);
      await smartRow
        .getByRole("button", { name: "Archive Renamed thread", exact: true })
        .click();
      await poll(
        async () => (await smartRow.count()) === 0 || !(await smartRow.isVisible()),
        { timeout: 10_000, message: "archived row hidden" },
      );
      await poll(async () => await page.locator("#archive-undo").isVisible(), {
        timeout: 10_000,
        message: "archive Undo banner visible",
      });
      await page.locator("#show-archived").click();
      await poll(
        async () =>
          (await page
            .locator(".archive-group .thread-row")
            .first()
            .isVisible()),
        { timeout: 10_000, message: "archive group shown" },
      );
      s = await byModel("smart", "?archived=1");
      eq(s.archived, true, "archived in API");
      // Invariant: an archived thread is never pinned — archiving cleared
      // the pin and the archived row carries no pin control at all.
      eq(s.pinned, false, "archiving cleared the pin in API");
      eq(
        await smartRow
          .getByRole("button", { name: /^(Pin|Unpin) / })
          .count(),
        0,
        "no pin control on archived row",
      );
      await revealRowControls(smartRow);
      await smartRow
        .getByRole("button", { name: "Restore Renamed thread", exact: true })
        .click();
      // Wait for a post-transition state that was FALSE while archived:
      // `smartRow` must leave `.archive-group` and appear in an active
      // `.thread-group` before clicking `.thread-main`, so the click cannot
      // race the Lustre WebSocket patch.
      const archivedSmart = page.locator(
        `.archive-group .thread-row[data-thread-id="${smart.id}"]`,
      );
      const activeSmart = page.locator(
        `.thread-group:not(.archive-group) .thread-row[data-thread-id="${smart.id}"] .thread-main`,
      );
      await poll(
        async () =>
          (await archivedSmart.count()) === 0 && (await activeSmart.isVisible()),
        {
          timeout: 10_000,
          message: "restored row moved out of archive-group into active list",
        },
      );
      // #67 contract: archiving the OPEN thread deliberately deselects
      // (`deselect` + sticky `suppress_autoselect`) and restoring does not
      // re-select — the chat pane stays blank (showing the compose-new bot
      // picker since bots exist) until a row is picked. Pin that contract
      // here, then re-select the restored thread: the always-visible
      // selected-row controls come back with the pick.
      eq(await selectedId(page), "", "archive-of-selection cleared the selection");
      await poll(async () => await page.locator("#composer-bot").isVisible(), {
        timeout: 10_000,
        message: "compose-new bot picker shown after archive-deselect",
      });
      await smartRow.locator(".thread-main").click();
      await poll(
        () =>
          page
            .locator("#model")
            .evaluate((el) => el.textContent === "Renamed thread"),
        { timeout: 10_000, message: "re-selected the restored thread" },
      );
      // Restored threads are active again: the pin control is back (the
      // pin itself stays cleared until re-pinned).
      await poll(
        async () =>
          await smartRow
            .getByRole("button", { name: "Pin Renamed thread", exact: true })
            .isVisible(),
        { timeout: 10_000, message: "pin control back after restore" },
      );

      // Delete the fast thread: overflow menu -> Delete -> two-step confirm.
      await openRowMenu(fastRow);
      await fastRow
        .getByRole("button", { name: "Delete Untitled thread", exact: true })
        .click();
      await fastRow
        .getByRole("button", { name: "Delete Untitled thread forever", exact: true })
        .click();
      await poll(async () => (await fastRow.count()) === 0, {
        timeout: 10_000,
        message: "deleted row gone",
      });
      const after = await threads();
      assert(!after.some((x) => x.id === fast.id), "deleted thread gone from API");
      eq(after.length, 1, "only the smart thread remains");
    });

    // -- 3c. utility tags: manual freeze refuses the racing apply --------
    // The organize test's first exchange armed the smart thread's
    // once-per-thread utility attempt; the branch request left at the
    // debounce and the fake held its reply on the `"utility:first"` gate
    // until after the manual rename + tags save above had flipped both
    // provenance columns to 'manual'. Wait for the reply to finish: the
    // store's both-column guard (auto_meta_upgrade) must refuse the late
    // apply — title AND tags stay exactly the manual set (utility-tags
    // plan §3.5).
    await test("utility: manual tags freeze refuses the racing model apply", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      try {
        // The smart thread's is the suite's FIRST utility request — its
        // exchange is the first committed turn of the run (the guard and
        // ui-made threads have not sent one yet).
        await poll(
          async () =>
            services.requests.filter(
              (r) => r.url === "/v1/chat/completions" && r.body.includes(UTILITY_DELTA),
            ).length >= 1,
          { timeout: 15_000, message: "utility branch request recorded" },
        );
        // The premise was OBSERVED in organize: `manualSavedAt` is when the
        // manual tags save poll completed — the tags save is the later of
        // the two saves — right before `"utility:first"` was released. That
        // timestamp must beat the held reply's completion — proving the
        // freeze was really in place while the apply was still in flight.
        const manualAt = manualSavedAt;
        assert(
          manualAt > 0,
          "organize did not record the manual save time",
        );
        services.releaseGate("utility:first");
        const reply = await poll(
          () => (services.utilityTimeline[0]?.completedAt ? services.utilityTimeline[0] : false),
          { timeout: 15_000, interval: 50, message: "held utility reply completed" },
        );
        assert(
          manualAt < reply.completedAt,
          `manual save (${manualAt}) must precede the held reply's completion ` +
            `(${reply.completedAt}) — this run did not stage the race`,
        );
        // The store refusal leaves no API-visible marker, so sample across
        // a brief post-completion window to ensure a late apply never flips
        // the manual title/tags.
        let smart = null;
        for (let i = 0; i < 6; i++) {
          if (i > 0) await sleep(200);
          smart = (
            await (await page.request.get(`${base}/threads`, { headers })).json()
          ).threads.find((s) => s.model === "smart");
          eq(smart.title, "Renamed thread", `manual title survived the utility apply (read ${i})`);
          eq(smart.title_source, "manual", `title still manual (read ${i})`);
          eq(smart.tags.join(","), "ops,infra", `manual tags survived the apply (read ${i}): ${smart.tags}`);
        }
        // The sidebar agrees: exactly the two manual chips — no model tag
        // (hostile or plain) ever landed on the row.
        const row = page.locator(`.thread-row[data-thread-id="${smart.id}"]`);
        await poll(async () => (await row.locator(".tag-chip").count()) === 2, {
          timeout: 10_000,
          message: "exactly the two manual chips",
        });
        const chips = await row.locator(".tag-chip").allTextContents();
        assert(
          chips.includes("ops") && chips.includes("infra"),
          `manual chips only: ${chips}`,
        );
      } finally {
        services.releaseGate("utility:first");
      }
    });

    // -- 4. text-only turn ---------------------------------------------------
    await test("turn: text-only round streams and completes", async () => {
      await sendAndWaitIdle(page, "case:text just answer");
      const user = await page.$$eval(".turn.user", (els) => els.map((e) => e.textContent));
      assert(user.some((t) => t.includes("case:text")), `user bubble: ${user}`);
      const assistant = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
      assert(assistant.some((t) => t.includes("Plain answer")), `assistant text: ${assistant}`);
    });

    // -- 4b. reasoning (chain of thought) -------------------------------------
    await test("reasoning: streams live, commits collapsed, replays on reload", async () => {
      services.armGate("reasoning:live");
      try {
        await page.fill("#input", "case:reasoning think it through");
        await page.press("#input", "Enter");
        // Live: an OPEN details block labelled "thinking…" whose body grows.
        await poll(
          async () => {
            const live = page.locator("details.turn.reasoning.live");
            if ((await live.count()) === 0) return false;
            const state = await live.last().evaluate((el) => ({
              open: el.open,
              label: el.querySelector("summary")?.textContent ?? "",
              body: el.querySelector(".reasoning-body")?.textContent ?? "",
            }));
            return (
              state.open && state.label.includes("thinking") && state.body.includes("weighing")
            );
          },
          { timeout: 30_000, interval: 100, message: "live thinking block streaming" },
        );
        services.releaseGate("reasoning:live");
        await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
          timeout: 120_000,
          message: "send re-enabled after reasoning turn",
        });
      } finally {
        services.releaseGate("reasoning:live");
      }
      // Committed: a CLOSED block also labelled "thinking" (one label for
      // both states, F8), rendered above the assistant text it preceded.
      const committed = await page.$$eval("details.turn.reasoning", (els) =>
        els.map((e) => ({
          open: e.open,
          label: e.querySelector("summary")?.textContent ?? "",
          body: e.querySelector(".reasoning-body")?.textContent ?? "",
        })),
      );
      assert(
        committed.some(
          (b) => !b.open && b.label.includes("thinking") && b.body.includes("carefully"),
        ),
        `committed reasoning block: ${JSON.stringify(committed)}`,
      );
      // The centered conversation column (F6) is the log's single child, so
      // the turn order lives one level down. Committed reasoning is a chip
      // INSIDE a .chip-row wrapper (chips flow together since #43), so the
      // scan flattens one level into chip rows to keep the order assertion.
      const classes = await page.$$eval("#log .conversation > *", (els) =>
        els.flatMap((e) => {
          if (/(^| )chip-group( |$)/.test(e.className)) {
            const row = e.querySelector(":scope > .chip-row");
            return row ? [...row.children].map((c) => c.className) : [];
          }
          return /(^| )chip-row( |$)/.test(e.className)
            ? [...e.children].map((c) => c.className)
            : [e.className];
        }),
      );
      // Within the LAST turn: its reasoning block must precede its answer.
      const reasoningAt = classes.findLastIndex((c) => /(^| )reasoning( |$)/.test(c));
      const answerAt = classes.findIndex(
        (c, i) => i > reasoningAt && /(^| )assistant( |$)/.test(c),
      );
      assert(
        reasoningAt !== -1 && answerAt !== -1 && reasoningAt < answerAt,
        `reasoning renders above the answer: ${classes}`,
      );
      // Reload: the reasoning replays from persistence, collapsed.
      await page.reload();
      await poll(
        async () =>
          (await page.locator("details.turn.reasoning:not(.live)").count()) > 0,
        { timeout: 30_000, message: "reasoning replayed after reload" },
      );
      const replayed = await page.locator("details.turn.reasoning:not(.live)").last().evaluate((el) => ({
        open: el.open,
        body: el.querySelector(".reasoning-body")?.textContent ?? "",
      }));
      assert(!replayed.open, `replayed reasoning collapsed: ${JSON.stringify(replayed)}`);
      assert(replayed.body.includes("carefully"), `replayed body: ${replayed.body}`);
    });

    await test("reasoning: a long trace follows inside its own body, pauses on scroll-up, resumes", async () => {
      // `.reasoning-body` is a scroll container of its own (40vh cap), so
      // once the trace outgrows it the newest text streams in below the
      // BODY's fold while #log stops growing — following #log alone left
      // the block parked at the top of its trace. Shrink the pane so the
      // cap is small enough that the scripted trace overflows it early
      // (the overflow is asserted as a precondition: a body that never
      // overflowed would make every follow check vacuous). Restored in
      // finally: test() swallows failures and keeps the suite running.
      const pane = page.viewportSize();
      await page.setViewportSize({ width: pane.width, height: 500 });
      const live = page.locator("details.turn.reasoning.live").last();
      const body = page.locator("details.turn.reasoning.live > .reasoning-body").last();
      const bodyState = () =>
        body.evaluate((el) => ({
          sh: el.scrollHeight,
          ch: el.clientHeight,
          top: el.scrollTop,
          fromBottom: el.scrollHeight - el.scrollTop - el.clientHeight,
          pinned: el.getAttribute("data-pinned"),
        }));
      const logState = () =>
        page.evaluate(() => {
          const sr = document.querySelector("lustre-server-component")?.shadowRoot;
          const log = sr?.getElementById("log");
          const jump = sr?.getElementById("jump-latest");
          return {
            fromBottom: log ? log.scrollHeight - log.scrollTop - log.clientHeight : -1,
            jumpShown: jump ? !jump.hidden : null,
            pinned: log ? log.getAttribute("data-pinned") : null,
          };
        });
      const releaseAllReasoningGates = () => {
        services.releaseGate("reasoning_long:paused");
        services.releaseGate("reasoning_long:resume");
        services.releaseGate("reasoning_long:reopen");
        services.releaseGate("reasoning_long:finish");
      };
      services.armGate("reasoning_long:paused");
      services.armGate("reasoning_long:resume");
      services.armGate("reasoning_long:reopen");
      services.armGate("reasoning_long:finish");
      let failed = true;
      try {
        await page.fill("#input", "case:reasoning_long think at length");
        await page.press("#input", "Enter");
        // Following: the body overflows its cap AND sits at its bottom, pinned.
        let first;
        await poll(
          async () => {
            first = await bodyState();
            return first.sh > first.ch + 1 && first.fromBottom < 4 && first.pinned === "true";
          },
          { timeout: 30_000, interval: 100, message: "live body overflows and follows" },
        );
        assert(first, `live body state: ${JSON.stringify(first)}`);
        // The user reads back: wheeling up inside the trace pauses the body's
        // follow — and is not a gesture against #log, whose pin must survive.
        const box = await body.boundingBox();
        assert(box, "live body has a bounding box");
        await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
        await page.mouse.wheel(0, -60);
        const paused = await poll(
          async () => {
            const s = await bodyState();
            return s.pinned === "false" &&
              (s.top === 0 || s.top < first.top - 20) &&
              s.fromBottom > 4
              ? s
              : false;
          },
          { timeout: 10_000, interval: 100, message: "scroll-up inside the trace pauses its follow" },
        );
        assert(paused, `body did not pause: ${JSON.stringify(paused)}`);
        // Release batch 2: paused means paused — the trace keeps growing
        // below while the view stays where the user left it.
        services.releaseGate("reasoning_long:paused");
        const drifted = await poll(
          async () => {
            const s = await bodyState();
            return s.sh > paused.sh + 8 && s.top <= paused.top + 1 && s.pinned === "false"
              ? s
              : false;
          },
          { timeout: 10_000, interval: 100, message: "paused body stays put while the trace grows" },
        );
        assert(drifted, `paused body moved: ${JSON.stringify(drifted)}`);
        const log = await logState();
        // Strict on purpose: the probe answers null when the shadow root or
        // #jump-latest is missing, and `!null` would pass vacuously.
        assert(
          log.jumpShown === false && log.pinned === "true",
          `a wheel-up inside the trace unpinned #log: ${JSON.stringify(log)}`,
        );
        // Back to the end: wait for pin to restore, then release batch 3 to
        // prove follow resumes near the bottom.
        await page.mouse.wheel(0, 10_000);
        await poll(
          async () => (await bodyState()).pinned === "true",
          { timeout: 10_000, interval: 100, message: "body re-pinned at bottom" },
        );
        services.releaseGate("reasoning_long:resume");
        const resumed = await poll(
          async () => {
            const s = await bodyState();
            return s.sh > drifted.sh + 8 && s.fromBottom < 4 && s.pinned === "true"
              ? s
              : false;
          },
          { timeout: 10_000, interval: 100, message: "follow resumes near the trace's end" },
        );
        assert(resumed, `follow did not resume: ${JSON.stringify(resumed)}`);
        // Collapse and reopen the live block: the close dropped the
        // scroll position, so reopening shows the trace from its end,
        // following again.
        await live.locator("summary").click();
        await poll(() => live.evaluate((el) => !el.open), {
          timeout: 5_000,
          message: "live block collapsed",
        });
        await live.locator("summary").click();
        services.releaseGate("reasoning_long:reopen");
        const reopened = await poll(
          async () => {
            const s = await bodyState();
            return s.sh > resumed.sh + 8 && s.fromBottom < 4 && s.pinned === "true"
              ? s
              : false;
          },
          { timeout: 10_000, interval: 100, message: "reopened live block follows from its end" },
        );
        assert(reopened, `reopened block did not follow: ${JSON.stringify(reopened)}`);
        // Restore the viewport while the long reasoning turn is still paused
        // mid-stream so #log's clientHeight grows and clamps scrollTop
        // downward; then release the final batch and verify #log stayed pinned.
        await page.setViewportSize(pane);
        services.releaseGate("reasoning_long:finish");
        failed = false;
      } finally {
        releaseAllReasoningGates();
        await page.setViewportSize(pane);
        // Let the long turn settle before the suite moves on — on failure
        // too: test() swallows the rejection and keeps running, and a
        // streaming turn left behind would overlap the next test (its
        // send is refused while #send is disabled). Best effort on the
        // failure path, so a timeout here never masks the original error;
        // loud on the success path.
        const settled = poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
          timeout: 120_000,
          message: "send re-enabled after the long reasoning turn",
        });
        if (failed) await settled.catch(() => {});
        else await settled;
      }
      // Restoring the viewport while the long reasoning turn is still
      // streaming grows #log's clientHeight and clamps scrollTop downward;
      // auto-follow must survive that clamp without unpinning.
      const afterRestore = await logState();
      assert(
        afterRestore.jumpShown === false && afterRestore.pinned === "true",
        `viewport restore + live trace commit unpinned #log: ${JSON.stringify(afterRestore)}`,
      );
      // The committed chip still carries the whole trace, collapsed.
      const committed = await page
        .locator("details.turn.reasoning:not(.live) > .reasoning-body")
        .last()
        .evaluate((el) => ({ text: el.textContent ?? "", open: el.parentElement?.open ?? null }));
      assert(!committed.open, `long committed reasoning collapsed: ${JSON.stringify(committed)}`);
      assert(committed.text.includes(`step ${REASONING_LONG_STEPS - 1}:`), `committed trace tail: ${committed.text.slice(-80)}`);
    });

    // -- 5. stop during streaming ---------------------------------------------
    await test("stop: mid-stream stop commits partial text", async () => {
      services.armGate("slow:stop");
      try {
        await page.fill("#input", "case:slow stream slowly");
        await page.press("#input", "Enter");
        // Wait until some streamed text is visible and Stop is enabled.
        await poll(
          async () => {
            const last = page.locator(".turn.assistant").last();
            const text = (await last.count()) > 0 ? await last.evaluate((el) => el.textContent.trim()) : "";
            const stopEnabled = await page.locator("#stop").evaluate((el) => !el.disabled);
            return text.length > 0 && stopEnabled;
          },
          { timeout: 30_000, message: "streaming bubble visible with stop enabled" },
        );
        const partial = await page.locator(".turn.assistant").last().evaluate((el) => el.textContent);
        await page.click("#stop");
        await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
          timeout: 30_000,
          message: "send re-enabled after stop",
        });
        const committed = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
        assert(committed.some((t) => t.startsWith(partial.trim().slice(0, 8))), `partial committed: ${committed}`);
      } finally {
        services.releaseGate("slow:stop");
      }
    });

    // -- 6. web_fetch tool loop ----------------------------------------------
    await test("tools: web_fetch chip opens a popup with args, result, and status", async () => {
      await sendAndWaitIdle(
        page,
        `case:fetch fetch http://127.0.0.1:${services.docPort}/doc.json`,
      );
      const chip = page.locator(".turn.tool[data-call-id]");
      await chip.first().waitFor({ timeout: 30_000 });
      // The chip itself is the popup opener: one compact button carrying
      // a non-color status glyph, the tool name, state tint, and an aria-label.
      const chipInfo = await chip.first().evaluate((el) => ({
        tool: el.getAttribute("data-tool"),
        label: el.getAttribute("aria-label"),
        done: el.classList.contains("done"),
        glyph: el.querySelector(".tool-glyph")?.textContent ?? "",
        name: el.querySelector(".tool-name")?.textContent ?? "",
        text: el.textContent,
      }));
      eq(chipInfo.tool, "web_fetch", "tool name");
      eq(chipInfo.done, true, "terminal tint class");
      eq(chipInfo.glyph, "✓", "completed status glyph");
      eq(chipInfo.name, "web_fetch", "tool name label");
      assert(chipInfo.label.includes("completed"), `aria status: ${chipInfo.label}`);
      eq(
        chipInfo.text.trim(),
        "✓web_fetch",
        "chip is glyph + name only — no inline preview",
      );
      // Clicking the chip opens the full-call popup.
      await chip.first().click();
      const pop = page.locator("dialog[open] article.tool-pop");
      await pop.waitFor({ timeout: 10_000 });
      const info = await pop.evaluate((el) => ({
        status: el.querySelector(".tool-status").textContent,
        sections: [...el.querySelectorAll("h3")].map((h) => h.textContent),
        pres: [...el.querySelectorAll("pre")].map((p) => p.textContent),
      }));
      eq(info.status, "completed", "terminal status");
      assert(info.sections.includes("Arguments"), `sections: ${info.sections}`);
      const args = info.pres[0];
      const result = info.pres[info.pres.length - 1];
      assert(args.includes(`/doc.json`), `full arguments: ${args}`);
      assert(result.includes("nexus-e2e-doc"), `full result: ${result}`);
      assert(result.includes("<script>alert"), "popup shows markup as text");
      // Inertness: the document keeps exactly its two static scripts (the
      // runtime module and the connection indicator), and the component's
      // shadow root — where rendered tool output lives, popup included —
      // has none.
      const scripts = await page.evaluate(() => ({
        document: document.querySelectorAll("script").length,
        shadow: document
          .querySelector("lustre-server-component")
          ?.shadowRoot?.querySelectorAll("script").length ?? -1,
      }));
      eq(scripts.document, 2, "static scripts only");
      eq(scripts.shadow, 0, "no scripts inside the component view");
      // Close the popup by clicking OUTSIDE the card — the backdrop
      // catcher dismisses it (the ✕ button path is covered in the
      // web_search test below). The fixed overlay must not block later
      // tests, so wait for it to be gone.
      await page.mouse.click(10, 10);
      await poll(
        () => page.locator("dialog[open]").count().then((c) => c === 0),
        { timeout: 10_000, message: "popup dismissed by outside click" },
      );
      const finalText = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
      assert(finalText.some((t) => t.includes("Fetch complete")), `final answer: ${finalText}`);
      // Auto-follow must survive the transitions this turn just exercised:
      // bubble -> tool chip -> bubble changes #log's height (the thinking
      // chip collapses at commit), and each shrink clamps scrollTop
      // downward. A drag-detector that reads that clamp as a user gesture
      // unpins and following dies for the rest of the turn.
      //
      // The distance-from-bottom check is only meaningful when #log
      // actually overflows — with a short transcript fromBottom reads ~0
      // whether or not following works (Cubic P2) — so shrink the pane
      // until it provably does, assert the overflow precondition
      // explicitly, then measure. try/finally restores the pane: the
      // test() helper swallows failures and keeps the suite running, and
      // the turn tests after this one need the full height back.
      const pane = page.viewportSize();
      await page.setViewportSize({ width: pane.width, height: 320 });
      let follow;
      try {
        await poll(
          async () => {
            follow = await page.evaluate(() => {
              const sr = document.querySelector("lustre-server-component")?.shadowRoot;
              const log = sr?.getElementById("log");
              const jump = sr?.getElementById("jump-latest");
              return {
                overflow: log ? log.scrollHeight > log.clientHeight + 1 : false,
                fromBottom: log ? log.scrollHeight - log.scrollTop - log.clientHeight : -1,
                jumpShown: jump ? !jump.hidden : null,
              };
            });
            return follow.overflow;
          },
          { timeout: 10_000, message: "#log overflows at the shrunk pane height" },
        );
        // A single sample can interleave with the observer's pin right as
        // the content first overflows, so sample until the follow holds;
        // a genuinely dead follow never recovers and the asserts below
        // fail with the last sampled state.
        await poll(
          async () => {
            follow = await page.evaluate(() => {
              const sr = document.querySelector("lustre-server-component")?.shadowRoot;
              const log = sr?.getElementById("log");
              const jump = sr?.getElementById("jump-latest");
              return {
                fromBottom: log ? log.scrollHeight - log.scrollTop - log.clientHeight : -1,
                jumpShown: jump ? !jump.hidden : null,
                pinned: log ? log.getAttribute("data-pinned") : null,
              };
            });
            return follow.fromBottom >= 0 && follow.fromBottom < 80 && follow.pinned === "true";
          },
          { timeout: 5_000, interval: 100, message: "auto-follow settled" },
        ).catch(() => {});
        assert(follow.fromBottom < 80, `auto-follow died mid-turn: ${JSON.stringify(follow)}`);
        assert(follow.pinned === "true", `auto-follow data-pinned not true: ${JSON.stringify(follow)}`);
        // Strict (=== false): the probe answers null when the shadow root or
        // #jump-latest is missing, and `!null` would pass vacuously.
        assert(
          follow.jumpShown === false,
          `jump button surfaced mid-turn: ${JSON.stringify(follow)}`,
        );
      } finally {
        await page.setViewportSize(pane);
      }
    });

    // -- 7. searxng__search tool loop ------------------------------------------
    await test("tools: searxng__search chip completes with stub result", async () => {
      await sendAndWaitIdle(page, "case:search look it up");
      const chip = page.locator(".turn.tool.done[data-tool='searxng__search']");
      await chip.first().waitFor({ timeout: 30_000 });
      await chip.first().click();
      const pop = page.locator("dialog[open] article.tool-pop");
      await pop.waitFor({ timeout: 10_000 });
      const result = await pop.locator("pre").last().textContent();
      assert(result.includes("nexus-e2e stub title"), `searxng stub result: ${result}`);
      await pop.locator("button.close").click();
      await poll(
        () => page.locator("dialog[open]").count().then((c) => c === 0),
        { timeout: 10_000, message: "popup closed" },
      );
    });

    // -- 8. loop chip appeared during tool turns -------------------------------
    await test("loop: iteration chip visible while streaming, sr-only after", async () => {
      // Wave 4 F10: the chip is never `hidden`/display:none — while idle it
      // stands down visually via .sr-only (keeping the completion notice in
      // the accessibility tree), while streaming it renders visibly.
      // Trigger another tool turn and catch the chip mid-flight — but only
      // once test 7's turn has settled, or the send would be refused busy
      // and no chip would ever appear.
      await poll(
        async () =>
          (await page.locator("#send").evaluate((el) => !el.disabled)) &&
          (await
            page
              .locator("#loop-status")
              .evaluate((el) => el.classList.contains("sr-only"))),
        { timeout: 90_000, message: "previous turn settled" },
      );
      services.armGate("fetch:round2");
      try {
        await page.fill("#input", "case:fetch fetch http://127.0.0.1:" + services.docPort + "/doc.json");
        await page.press("#input", "Enter");
        // `#loop-status` stays mounted as an always-exposed polite live region
        // and hides visually via `.sr-only` when idle or completed (Wave 4 F10).
        let chip = "";
        await poll(
          async () => {
            const state = await page.locator("#loop-status").evaluate((el) => ({
              visible: !el.classList.contains("sr-only"),
              text: (el.textContent ?? "").trim(),
            }));
            if (state.visible) {
              chip = state.text;
              return true;
            }
            return false;
          },
          { timeout: 60_000, interval: 50, message: "loop chip visible" },
        );
        // The scripted model streams fast, so the chip may already have moved
        // past iteration 1 — assert the humanized shape and cap, not the exact step.
        assert(
          /Step \d+\/8 · (Waiting for model|Running tools|Limit reached|Working)/.test(chip),
          `chip text: ${chip}`,
        );
        services.releaseGate("fetch:round2");
        await poll(
          () =>
            page
              .locator("#loop-status")
              .evaluate((el) => el.classList.contains("sr-only")),
          {
            timeout: 90_000,
            message: "loop chip hidden after turn",
          },
        );
        const doneNotice = (await page.textContent("#loop-status"))?.trim() ?? "";
        eq(doneNotice, "Reply complete", "sr-only completion notice after turn");
      } finally {
        services.releaseGate("fetch:round2");
      }
    });

    // -- 9. reconnect / replay ---------------------------------------------------
    await test("reconnect: reload replays full tool history as chips", async () => {
      await page.reload();
      await connected(page);
      await page.waitForSelector(".turn.tool[data-call-id]", { timeout: 30_000 });
      const chips = await page.$$eval(".turn.tool[data-call-id]", (els) =>
        els.map((el) => ({
          id: el.getAttribute("data-call-id"),
          tool: el.getAttribute("data-tool"),
          done: el.classList.contains("done"),
          label: el.getAttribute("aria-label"),
        })),
      );
      const fetchChips = chips.filter((c) => c.tool === "web_fetch");
      const searchChips = chips.filter((c) => c.tool === "searxng__search");
      assert(fetchChips.length === 2, `two fetch chips replayed: ${JSON.stringify(chips)}`);
      eq(searchChips.length, 1, "one search chip replayed");
      assert(chips.every((c) => c.done && c.label.includes("completed")), "all replayed chips completed");
      assert(chips.every((c) => c.id.startsWith("call_")), "stable call ids preserved");
      // A replayed chip still opens its popup with the result attached.
      await page.locator(".turn.tool.done[data-tool='searxng__search']").first().click();
      const pop = page.locator("dialog[open] article.tool-pop");
      await pop.waitFor({ timeout: 10_000 });
      const result = await pop.locator("pre").last().textContent();
      assert(result.includes("nexus-e2e stub title"), `replayed result in popup: ${result}`);
      await pop.locator("button.close").click();
      await poll(
        () => page.locator("dialog[open]").count().then((c) => c === 0),
        { timeout: 10_000, message: "popup closed" },
      );
      // Tool events must never render as model text.
      const assistantText = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
      assert(
        assistantText.every((t) => !t.includes("call_") && !t.includes("web_fetch") && !t.includes("searxng__search")),
        `assistant bubbles free of tool noise: ${assistantText}`,
      );
      const userText = await page.$$eval(".turn.user", (els) => els.map((e) => e.textContent));
      assert(userText.some((t) => t.includes("case:fetch")), "user bubbles replayed");
    });

    // -- 9b. mid-turn reload (in-flight replay) ----------------------------------
    await test("mid-turn reload: finished rounds replay while the turn still runs", async () => {
      // A tool round completes and is broadcast; the final round then holds
      // the stream open (fetchslow). Reloading mid-hold used to drop every
      // already-broadcast round: the committed transcript did not hold them
      // until WorkerDone, so Join replayed nothing of the running turn.
      // This thread already carries earlier tests' turns, so the new turn's
      // cards are identified positionally (the DOM renders oldest-first).
      const cardsBefore = await page.$$eval(".turn.tool[data-call-id]", (els) => els.length);
      services.armGate("fetchslow:round2");
      try {
        await page.fill(
          "#input",
          `case:fetchslow fetch http://127.0.0.1:${services.docPort}/doc.json`,
        );
        await page.press("#input", "Enter");
        const myChips = () =>
          page.$$eval(".turn.tool[data-call-id]", (els, before) =>
            els
              .slice(before)
              .map((el) => ({
                done: el.classList.contains("done"),
                label: el.getAttribute("aria-label") ?? "",
              })),
          cardsBefore,
        );
        // Round 1 done: one completed fetch chip, pre-reload.
        await poll(
          async () => {
            const chips = await myChips();
            return chips.length === 1 && chips[0].done;
          },
          { timeout: 30_000, interval: 100, message: "round 1 chip completed" },
        );
        // Reload while the final round holds the stream open. The thread
        // re-opens via the route query (page shell persistence).
        await page.reload();
        await connected(page);
        // The finished round replays from the thread's in-flight mirror:
        // same single completed chip. Its popup carries the result.
        await poll(
          async () => {
            const chips = await myChips();
            return chips.length === 1 && chips[0].done;
          },
          { timeout: 30_000, interval: 100, message: "in-flight round replayed after reload" },
        );
        await page.locator(".turn.tool[data-call-id]").last().click();
        const pop = page.locator("dialog[open] article.tool-pop");
        await pop.waitFor({ timeout: 10_000 });
        const result = await pop.locator("pre").last().textContent();
        assert(result.includes("nexus-e2e-doc"), `replayed result in popup: ${result}`);
        await pop.locator("button.close").click();
        await poll(
          () => page.locator("dialog[open]").count().then((c) => c === 0),
          { timeout: 10_000, message: "popup closed" },
        );
        // Release round 2: the turn was NOT restarted — the held final text
        // lands live and #send re-enables when the same turn finishes.
        services.releaseGate("fetchslow:round2");
        await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
          timeout: 60_000,
          message: "turn finished live after mid-turn reload",
        });
        const texts = await page.$$eval(".turn.assistant", (els) =>
          els.map((e) => e.textContent),
        );
        assert(
          texts.some((t) => t.includes("nexus-e2e-doc")),
          `final text streamed live: ${texts}`,
        );
      } finally {
        services.releaseGate("fetchslow:round2");
      }
    });

    // -- 10. iteration guard (max=2 instance) -------------------------------------
    await test("guard: max-iteration turn renders terminal state", async () => {
      await ensureLoggedIn(page, guardBase);
      await page.goto(`${guardBase}/`);
      await connected(page);
      // No thread is minted at boot, and threads are born from bots now:
      // compose-new — pick a bot beside the composer and send; the send
      // itself starts the thread AND the turn (the instances share the
      // database, so a bot made here is visible; the reload lands its
      // row in the picker).
      // The bot registry is in-memory per instance and boot-loaded: the
      // guard instance must learn the bot through its OWN API, or its
      // compose picker (served by the guard's registry) never lists it.
      const guardBotId = await createBot("smart", "guard-bot", guardBase);
      await page.reload();
      await connected(page);
      await page.click("#new-thread");
      await poll(
        async () => (await page.locator("#bot-picker option").count()) >= 1,
        { timeout: 15_000, message: "guard picker lists the bot" },
      );
      await page.selectOption("#bot-picker", guardBotId);
      await page.fill("#input", "case:loop never stop calling tools");
      await page.press("#input", "Enter");
      await poll(
        async () => (await page.locator("#thread-list .thread-main").count()) === 1,
        { timeout: 15_000, message: "guard thread appears" },
      );
      // The turn IS the send; the Send button re-enabling proves it
      // ended (failed at the guard — that is the state under test).
      await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
        timeout: 120_000,
        message: "guard turn ended",
      });
      // Guard terminal: chip reached guard phase, note rendered, send re-enabled.
      const note = page.locator(".note.err");
      await note.first().waitFor({ timeout: 90_000 });
      const noteText = await note.first().textContent();
      assert(
        noteText.includes("iteration guard: reached max 2 model round-trips"),
        `guard note: ${noteText}`,
      );
      const chips = await page.$$eval(".turn.tool[data-call-id]", (els) => els.map((el) => ({
        label: el.getAttribute("aria-label") ?? "",
      })));
      assert(chips.length >= 1 && chips.every((c) => c.label.includes("completed")), `completed rounds kept: ${JSON.stringify(chips)}`);
      // Wave 4 F10: idle/completed chips stand down via .sr-only (never the
      // hidden attribute — screen readers keep the completion notice).
      const chipSrOnly = await page
        .locator("#loop-status")
        .evaluate((el) => el.classList.contains("sr-only"));
      eq(chipSrOnly, true, "chip sr-only after terminal failure");
    });

    // -- 11. byte-identical prefixes (controlled evidence) -------------------------
    await test("prefix: recorded request bodies grow by suffix only", async () => {
      const chats = services.requests.filter((r) => r.url === "/v1/chat/completions");
      assert(chats.length >= 8, `recorded chat requests: ${chats.length}`);
      // Keep raw evidence for the verification report.
      writeFileSync(
        new URL("./requests.json", import.meta.url),
        JSON.stringify(chats.map((c) => c.body), null, 2),
      );
      // Utility-title branches (utility-titles plan §4.1) reuse the
      // thread's frozen envelope plus exactly the UTILITY_DELTA above, so
      // they are not suffix-growths of the chat chain; they are judged by
      // their own contract after the chain scan, not lumped into it.
      const isUtility = (chat) => chat.body.includes(UTILITY_DELTA);
      const turnChats = chats.filter((c) => !isUtility(c));
      // Requests from the two nexus instances interleave in one log; a
      // request that does not extend the previous one starts a new chain
      // (one chain per thread). Every chain must grow by suffix only.
      const chains = [];
      for (const chat of turnChats) {
        const last = chains[chains.length - 1];
        if (last && extendsRequest(last[last.length - 1].body, chat.body)) {
          last.push(chat);
        } else {
          chains.push([chat]);
        }
      }
      eq(chains.length, 2, `thread chains (main + guard): ${chains.map((c) => c.length)}`);
      for (const [i, chain] of chains.entries()) {
        assert(chain.length >= 2, `chain ${i} too short: ${chain.length}`);
        for (let j = 1; j < chain.length; j++) {
          assert(
            extendsRequest(chain[j - 1].body, chain[j].body),
            `chain ${i}: request ${j} does not extend ${j - 1} by suffix`,
          );
        }
      }
      // Each utility branch must extend its thread's committed transcript
      // byte-for-byte (the branch point is the last committed turn), and
      // its envelope must be the frozen one with exactly the documented
      // delta at exactly the documented spot — no other byte may move.
      for (const utility of chats.filter(isUtility)) {
        const branchBase = [...chats.slice(0, chats.indexOf(utility))]
          .reverse()
          .find((c) => !isUtility(c));
        assert(branchBase, "utility branch has a preceding chat request");
        const base = bodyParts(branchBase.body);
        const next = bodyParts(utility.body);
        assert(
          next.messages.startsWith(base.messages.slice(0, -1)),
          "utility branch extends the committed transcript prefix",
        );
        assert(
          next.envelope ===
            base.envelope.replace(
              ',"stream":true,"stream_options":{"include_usage":true}',
              `,"stream":true,"stream_options":{"include_usage":true}${UTILITY_DELTA}`,
            ),
          "utility envelope differs by exactly the max_completion_tokens delta",
        );
      }
    });

    // -- 12. mobile viewport + per-client runtimes -----------------------------
    // Since the per-client runtime break every /ws connection owns its
    // model: a second context gets a fresh runtime (its own auto-selection
    // and Hello replay, never an inherited view), panels no longer mirror
    // between contexts, and a reload re-opens the context's own
    // last-selected thread (persisted client-side, re-supplied on the
    // /ws route). A second thread created in the mobile context makes
    // the divergence real: the two contexts hold DIFFERENT selections at
    // the same time, which a shared runtime could never show. The mobile
    // overflow check stays.
    await test("mobile: independent per-client view, no overflow with cards", async () => {
      const desktop = await browser.newContext({ viewport: { width: 1280, height: 900 } });
      const dpage = await desktop.newPage();
      track(dpage);
      await ensureLoggedIn(dpage, base);
      await dpage.goto(`${base}/`);
      await connected(dpage);
      await dpage.waitForSelector("#thread-list .thread-main", { timeout: 30_000 });

      const mobile = await browser.newContext({ viewport: { width: 390, height: 844 } });
      const mpage = await mobile.newPage();
      track(mpage);
      await ensureLoggedIn(mpage, base);
      await mpage.goto(`${base}/`);
      await connected(mpage);
      // Fresh runtime, fresh model: the thread re-opens through this
      // connection's own auto-selection and Hello replay, not an
      // inherited view (the shared runtime used to mirror the first
      // context's state into every later context).
      await mpage.waitForSelector(".turn.tool[data-call-id]", { timeout: 30_000 });
      const first = await selectedId(mpage);
      assert(first, "mobile context has its own selection");
      eq(
        await selectedId(dpage),
        first,
        "fresh context auto-selects like any fresh model",
      );

      // Selection state is per-client: open the mobile sidebar drawer and
      // enter compose-new (auto-closing the drawer). The bot picker beside
      // the composer on mobile must not appear on the desktop context,
      // whose selection stays put.
      await mpage.click("#drawer-toggle");
      await mpage.waitForSelector("#layout.drawer-open #new-thread", { timeout: 15_000 });
      await mpage.click("#new-thread");
      await poll(
        async () => await mpage.locator("#composer-bot").isVisible(),
        { timeout: 15_000, message: "mobile compose-new picker visible" },
      );
      eq(
        await mpage.locator("#layout.drawer-open").count(),
        0,
        "mobile drawer auto-closes on New",
      );
      eq(
        await dpage.locator("#composer-bot").count(),
        0,
        "desktop stays in its thread (no picker)",
      );

      const overflow = await mpage.evaluate(() => ({
        scrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
      }));
      assert(overflow.scrollWidth <= overflow.innerWidth + 1, `overflow: ${JSON.stringify(overflow)}`);

      // Wave 2 (F3 + F7): below 900px the sidebar hides behind the slide-over
      // drawer at rest so `#chat` gets full viewport height beneath the header
      // and `#settings` stays cleanly inside the 390px viewport.
      const mobileBox = await mpage.evaluate(() => {
        const sr = document.querySelector("lustre-server-component")?.shadowRoot;
        const rect = (el) => (el ? el.getBoundingClientRect() : null);
        const header = rect(sr?.querySelector("header"));
        const settings = rect(sr?.getElementById("settings"));
        const aside = sr?.getElementById("sidebar");
        const chat = rect(sr?.getElementById("chat"));
        const composer = rect(sr?.getElementById("composer"));
        return {
          asideDisplay: aside ? getComputedStyle(aside).display : null,
          headerBottom: header?.bottom,
          settingsRight: settings?.right,
          innerWidth: window.innerWidth,
          innerHeight: window.innerHeight,
          chatTop: chat?.top,
          chatHeight: chat?.height,
          composerBottom: composer?.bottom,
        };
      });
      eq(
        mobileBox.asideDisplay,
        "none",
        `mobile sidebar is hidden in drawer at rest: ${JSON.stringify(mobileBox)}`,
      );
      assert(
        mobileBox.settingsRight <= mobileBox.innerWidth + 1,
        `Settings clipped off-screen at 390px: ${JSON.stringify(mobileBox)}`,
      );
      assert(
        mobileBox.chatTop >= mobileBox.headerBottom - 2 &&
          mobileBox.chatTop <= mobileBox.headerBottom + 2 &&
          mobileBox.chatHeight >= mobileBox.innerHeight - mobileBox.headerBottom - 2 &&
          mobileBox.chatTop + mobileBox.chatHeight >= mobileBox.composerBottom - 2 &&
          mobileBox.composerBottom <= mobileBox.innerHeight + 1,
        `chat does not fill viewport or composer is off-screen: ${JSON.stringify(mobileBox)}`,
      );

      // ui-polish F4's successor: the compose picker rides the composer
      // at the BOTTOM of the viewport, so it lands on screen on a phone
      // by construction — measure it as-is (compose-new is still armed
      // from the per-client check above).
      const pickBox = await mpage.locator("#composer-bot").evaluate((el) => {
        const r = el.getBoundingClientRect();
        return { top: r.top, bottom: r.bottom, inner: window.innerHeight };
      });
      assert(
        pickBox.top >= 0 && pickBox.bottom <= pickBox.inner,
        `compose picker off-screen: ${JSON.stringify(pickBox)}`,
      );

      // Desktop height clamp: a transcript must scroll inside #log, never
      // grow the document. The #layout grid needs its explicit
      // `grid-template-rows: minmax(0,1fr)` — without it the implicit auto
      // row sizes to #chat's content, the page scrollbar appears, and the
      // auto-follow script has nothing to scroll (the mobile breakpoint
      // always had explicit rows, which is why this only bit desktop).
      // The transcript must be long enough that #log genuinely overflows,
      // so wait for the replayed history before measuring.
      await dpage.waitForSelector(".turn.tool[data-call-id]", { timeout: 30_000 });
      const dOverflow = await dpage.evaluate(() => {
        const sr = document.querySelector("lustre-server-component")?.shadowRoot;
        const layout = sr?.getElementById("layout");
        const log = sr?.getElementById("log");
        return {
          docScrollHeight: document.documentElement.scrollHeight,
          innerHeight: window.innerHeight,
          layoutScrollH: layout?.scrollHeight,
          layoutClientH: layout?.clientHeight,
          logScrolls: log ? log.scrollHeight > log.clientHeight + 1 : false,
          logScrollH: log?.scrollHeight,
          logClientH: log?.clientHeight,
        };
      });
      assert(
        dOverflow.logScrolls,
        `#log does not scroll internally with a long transcript: ${JSON.stringify(dOverflow)}`,
      );
      assert(
        dOverflow.docScrollHeight <= dOverflow.innerHeight + 1,
        `desktop page grows instead of #log scrolling: ${JSON.stringify(dOverflow)}`,
      );
      assert(
        dOverflow.layoutScrollH <= dOverflow.layoutClientH + 1,
        `#layout row is content-sized (missing grid-template-rows): ${JSON.stringify(dOverflow)}`,
      );

      // ui-polish F6: the log's children live in one centered column, so a
      // wide pane no longer pins user and assistant bubbles to opposite
      // edges. Assert the geometry, not just the class: the column must be
      // narrower than the pane AND horizontally centered inside it.
      const column = await dpage.evaluate(() => {
        const sr = document.querySelector("lustre-server-component")?.shadowRoot;
        const log = sr?.getElementById("log");
        const col = sr?.querySelector("#log > .conversation");
        const jump = sr?.getElementById("jump-latest");
        if (!log || !col || !jump) return null;
        const l = log.getBoundingClientRect();
        const c = col.getBoundingClientRect();
        return {
          paneWidth: l.width,
          colWidth: c.width,
          leftGap: c.left - l.left,
          rightGap: l.right - c.right,
          // The jump button is hidden until the autoscroll script unpins,
          // so measure its ANCHORING structurally instead of geometrically:
          // it must sit in `#log-wrap` (the positioned ancestor), never
          // inside the column, or it would drift with the column's width.
          jumpParent: jump.parentElement?.id ?? "",
          wrapPosition: getComputedStyle(jump.parentElement).position,
          colPosition: getComputedStyle(col).position,
        };
      });
      assert(column, "#log renders the centered .conversation column");
      assert(
        column.colWidth < column.paneWidth - 1,
        `column fills the pane, so turns stay edge-pinned: ${JSON.stringify(column)}`,
      );
      assert(
        Math.abs(column.leftGap - column.rightGap) <= 1,
        `column is not centered: ${JSON.stringify(column)}`,
      );
      assert(
        column.jumpParent === "log-wrap" && column.wrapPosition === "relative",
        `jump-to-latest is not anchored to the pane: ${JSON.stringify(column)}`,
      );
      assert(
        column.colPosition === "static",
        `column became a containing block for the jump button: ${JSON.stringify(column)}`,
      );

      // Diverge the contexts for real: start a second thread from the
      // mobile context's composer — pick a bot, send the draft; the send
      // creates the thread and selects it. The desktop context's model
      // never learns of it (the draft's auto-title does broadcast a
      // sidebar refresh — but the desktop REFRESH only relists what it
      // asks for; the divergence is the selection, asserted below), so
      // mobile holds the new thread while desktop keeps the original —
      // two live connections, two different selections.
      const divergeBotId = await createBot("smart", "diverge-bot");
      await mpage.reload();
      await connected(mpage);
      await mpage.click("#drawer-toggle");
      await mpage.waitForSelector("#layout.drawer-open #new-thread", { timeout: 15_000 });
      await mpage.click("#new-thread");
      await poll(
        async () => (await mpage.locator("#bot-picker option").count()) >= 1,
        { timeout: 15_000, message: "mobile compose picker lists bots" },
      );
      await mpage.selectOption("#bot-picker", divergeBotId);
      await mpage.fill("#input", "case:mobile diverge draft");
      await mpage.press("#input", "Enter");
      await poll(
        async () => (await mpage.locator("#thread-list .thread-main").count()) === 2,
        { timeout: 15_000, message: "second thread appears on mobile" },
      );
      const second = await selectedId(mpage);
      assert(second && second !== first, `mobile moved to its new thread: ${second} vs ${first}`);
      eq(
        await selectedId(dpage),
        first,
        "desktop keeps its own selection while mobile diverges",
      );
      // MetaUpdated is scoped to subscribers of the mutated thread: desktop
      // is subscribed to `first` (not `second`), so its list stays at 1 until
      // it refreshes, while mobile holds its newly created second thread.
      // Poll across a bounded window asserting the count stays 1 throughout
      // (so a transient or delayed unsolicited refresh would be caught).
      const absenceDeadline = Date.now() + 750;
      while (Date.now() < absenceDeadline) {
        eq(
          await dpage.locator("#thread-list .thread-main").count(),
          1,
          "desktop stays on its own thread list without unsolicited refresh",
        );
        await sleep(100);
      }

      // Reload: the context's own last-selected thread (the second one —
      // not the auto-selected first) comes back through the client-
      // supplied route parameter, and the opened panel — per-connection
      // state — does not survive.
      await mpage.reload();
      await connected(mpage);
      await poll(
        async () => (await selectedId(mpage)) === second,
        { timeout: 15_000, message: "reload restores the diverged selection" },
      );
      eq(
        await mpage.locator("#composer-bot").count(),
        0,
        "compose-new state does not survive a reload (the selection does)",
      );
      eq(
        await selectedId(dpage),
        first,
        "desktop selection untouched by the mobile reload",
      );

      // Touch devices and sidebar density (ui-polish F2): the hover half
      // of the reveal must be off, so the selected row is the reachable
      // case. A dedicated hasTouch context rather than reusing this one,
      // so the per-client assertions above stay pointer-only.
      const touch = await browser.newContext({
        viewport: { width: 390, height: 844 },
        hasTouch: true,
        isMobile: true,
      });
      const tpage = await touch.newPage();
      track(tpage);
      await ensureLoggedIn(tpage, base);
      await tpage.goto(`${base}/`);
      await connected(tpage);
      await tpage.locator("#drawer-toggle").tap();
      await tpage.waitForSelector("#layout.drawer-open .thread-row", { timeout: 15_000 });
      const touchState = await tpage.evaluate(() => {
        const sr = document
          .querySelector("lustre-server-component")
          ?.shadowRoot;
        const rows = [...sr.querySelectorAll(".thread-row")];
        return {
          hoverHover: matchMedia("(hover: hover)").matches,
          rows: rows.map((r) => ({
            selected: r.classList.contains("selected"),
            shown:
              getComputedStyle(r.querySelector(".row-controls")).display !==
              "none",
          })),
        };
      });
      eq(
        touchState.hoverHover,
        false,
        "touch context reports no hover capability",
      );
      assert(
        touchState.rows.some((r) => r.selected && r.shown),
        "the selected row shows its controls on touch",
      );
      assert(
        !touchState.rows.some((r) => !r.selected && r.shown),
        "an unselected row keeps its controls hidden on touch",
      );
      // And a tap selects (auto-closing the drawer); reopening the drawer
      // reveals the newly selected row's controls on touch.
      const untapped = tpage
        .locator(".thread-row:not(.selected) .thread-main")
        .first();
      if (await untapped.count()) {
        await untapped.tap();
        await poll(
          async () => (await tpage.locator("#layout.drawer-open").count()) === 0,
          { timeout: 10_000, message: "tap selects and auto-closes drawer" },
        );
        await tpage.locator("#drawer-toggle").tap();
        await poll(
          async () =>
            await tpage
              .locator(".thread-row.selected .row-controls")
              .first()
              .isVisible(),
          { timeout: 10_000, message: "reopening drawer shows selected controls" },
        );
      }
      await touch.close();

      // Leave one thread behind, as the suite found it: later tests
      // count rows and chat-request chains.
      await mpage.request.delete(`${base}/threads/${second}`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      await desktop.close();
      await mobile.close();
    });

    // -- 11. connection indicator ----------------------------------------------
    await test("indicator: dot goes red when the backend dies, green on reconnect", async () => {
      // The dot is server-rendered, so a dead backend can never push the
      // "off" view; the page must flip it from the client runtime's own
      // lustre:close event. Uses the guard instance (done with its turn).
      const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
      const ipage = await ctx.newPage();
      track(ipage);
      await ensureLoggedIn(ipage, guardBase);
      await ipage.goto(`${guardBase}/`);
      await connected(ipage);

      await guard.stop();
      await ipage.waitForSelector("#status.off", { timeout: 15_000 });
      eq(
        await ipage.locator("#status").evaluate((el) => el.textContent),
        "○",
        "dot glyph while offline",
      );
      // ui-polish F8: the label is the dot's text twin and flips with it.
      eq(
        await ipage.locator("#status-label").evaluate((el) => el.textContent),
        "offline",
        "connection label while offline",
      );

      guard = startNexus({ port: guardPort, maxToolIterations: 2 });
      await waitHealthy(guardPort, guard);
      // The client runtime auto-reconnects (500ms backoff) and remounts the
      // server view, whose dot renders live again.
      await connected(ipage);
      eq(
        await ipage.locator("#status").evaluate((el) => el.textContent),
        "●",
        "dot glyph after reconnect",
      );
      eq(
        await ipage.locator("#status-label").evaluate((el) => el.textContent),
        "connected",
        "connection label after reconnect",
      );
      await ctx.close();
    });

    // -- 13. provider management (P5) ----------------------------------------
    // The P5 acceptance, end to end through the real UI — inside the
    // Settings view (the header button swaps the main area; provider
    // management lives there): create a provider in Settings, test the
    // seeded provider's connection (live model aliases), then pin a
    // thread to it THROUGH A BOT (threads are bot-only now) and stream
    // a turn. Then the guard rails: the delete is refused while the
    // thread's bot pins the provider, and disable/enable gate bot
    // creates.
    await test("providers: create in UI, pick, pin a thread, stream a turn", async () => {
      // Back on the MAIN instance: test 10 navigated `page` to the guard
      // instance, and the indicator test used its own context.
      await page.goto(`${base}/`);
      await connected(page);
      const fakeUrl = `http://127.0.0.1:${services.bifrostPort}/v1`;

      // Provider management lives in the Settings view — open it and
      // switch to the Providers tab (Bots comes first and is the default
      // once providers exist).
      await openSettings(page);
      {
        const botsTab = await page.locator("#tab-bots").boundingBox();
        const providersTab = await page.locator("#tab-providers").boundingBox();
        assert(
          botsTab.y < providersTab.y,
          `Bots tab sits above Providers in nav: bots=${botsTab.y}, providers=${providersTab.y}`,
        );
      }
      await settingsTab(page, "providers");

      // The page lists the seeded keyless provider.
      await poll(
        async () => (await page.locator("#providers-panel .provider-row").count()) === 1,
        { timeout: 15_000, message: "seeded provider row" },
      );
      const seededRow = page.locator("#providers-panel .provider-row").first();
      assert(
        (await seededRow.locator(".provider-sub").textContent()) === fakeUrl,
        "seeded provider base url",
      );
      assert((await seededRow.locator(".badge").textContent()) === "keyless", "keyless badge");

      // F7 restyle geometry (which the offline suite cannot see): the
      // tab rail sits LEFT of the body column, the active section is a
      // centered column inside that body, and provider rows render as
      // bordered cards.
      {
        const pane = await page.locator("#settings-page").boundingBox();
        const nav = await page.locator("#settings-nav").boundingBox();
        const body = await page.locator(".settings-body").boundingBox();
        const section = await page.locator("#providers-panel").boundingBox();
        assert(
          nav.x + nav.width <= section.x,
          `tab rail left of section: nav ends ${nav.x + nav.width}, section starts ${section.x}`,
        );
        assert(
          section.width < pane.width - 100,
          `settings column narrower than pane: ${section.width} vs ${pane.width}`,
        );
        const delta = Math.abs(
          section.x + section.width / 2 - (body.x + body.width / 2),
        );
        assert(delta < 2, `settings column centered in body: delta ${delta}px`);
        const border = await seededRow.evaluate(
          (el) =>
            `${getComputedStyle(el).borderTopStyle} ${getComputedStyle(el).borderTopWidth}`,
        );
        eq(border, "solid 1px", "provider row renders as a bordered card");
      }

      // The Test control fetches the provider's live model list on
      // demand and renders the fake gateway's aliases.
      await seededRow.getByRole("button", { name: /^Test provider / }).click();
      await poll(
        async () =>
          (await seededRow.locator(".models-status.ok").textContent())
            ?.includes("smart")
          && (await seededRow.locator(".models-status.ok").textContent())
            ?.includes("fast"),
        { timeout: 15_000, message: "test button lists model aliases" },
      );

      // Add a second keyless provider through the UI form. First submit a
      // bad base URL (missing /v1) to pin issue #194: the form stays open,
      // preserves the user's typed inputs, marks the offending input
      // `aria-invalid="true"`, and renders the inline field error.
      await page.click("#add-provider");
      await page.fill('#add-provider-form input[name="name"]', "ui-made");
      await page.fill('#add-provider-form input[name="base_url"]', "http://127.0.0.1:9999");
      await page.locator('#add-provider-form button[type="submit"]').click();
      await poll(
        async () =>
          (await page.locator('#add-provider-form input[name="base_url"]').getAttribute("aria-invalid")) === "true",
        { timeout: 15_000, message: "invalid base_url highlighted with aria-invalid" },
      );
      // Wave 6 F4: focus moved OFF the submit button onto the offending
      // field (dialog_js watches aria-invalid appear inside the open
      // dialog), so keyboard and screen-reader users land where the
      // problem is — the field's aria-describedby names the inline error.
      await poll(
        async () =>
          (await page
            .locator('#add-provider-form input[name="base_url"]')
            .evaluate((el) => el === el.getRootNode().activeElement)),
        { timeout: 10_000, message: "focus moved to the invalid field" },
      );
      assert(await page.locator("#add-provider-form").isVisible(), "add-provider form stays open on error");
      eq(
        await page.locator('#add-provider-form input[name="name"]').inputValue(),
        "ui-made",
        "name input preserved after failed submit",
      );
      eq(
        await page.locator('#add-provider-form input[name="base_url"]').inputValue(),
        "http://127.0.0.1:9999",
        "base_url input preserved after failed submit",
      );
      assert(
        (await page.locator("#add-provider-form small.field-error").textContent())
          ?.includes("ending in /v1"),
        "inline field error explains /v1 requirement",
      );

      // Fix the base URL and re-submit: creates the provider and closes the form.
      await page.fill('#add-provider-form input[name="base_url"]', fakeUrl);
      await page.locator('#add-provider-form button[type="submit"]').click();
      const madeRow = page.locator('.provider-row[data-provider-id]', { hasText: "ui-made" }).first();
      await poll(async () => await madeRow.isVisible(), {
        timeout: 15_000,
        message: "created provider row appears",
      });
      await poll(async () => !(await page.locator("#add-provider-form").isVisible()), {
        timeout: 10_000,
        message: "add-provider form closes after success",
      });
      const madeId = await madeRow.getAttribute("data-provider-id");
      // The API agrees: masked metadata, keyless, never a key.
      const providers = await (
        await page.request.get(`${base}/providers`, { headers: { authorization: `Bearer ${TOKEN}` } })
      ).json();
      const made = providers.providers.find((p) => p.id === madeId);
      eq(made.name, "ui-made", "created provider in API");
      eq(made.has_key, false, "created provider keyless in API");
      eq(made.base_url, fakeUrl, "created provider url in API");

      // Back to chat to start a thread on the new provider — the only
      // way threads begin now: a BOT carrying the pin (provider
      // ui-made, alias smart), composed in the UI. The provider pin is
      // asserted through the API and the streamed turn below.
      await backToChat(page);
      const headers13 = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
      const madeBotRes = await page.request.post(`${base}/bots`, {
        data: { name: `ui-made-bot-${Date.now()}`, provider: madeId, model: "smart" },
        headers: headers13,
      });
      eq(madeBotRes.status(), 201, "bot on the new provider created");
      const madeBotId = (await madeBotRes.json()).id;
      // An API-side bot create is out of band for a live /ws connection,
      // so reload to pick up the new bot in the compose picker.
      await page.reload();
      await connected(page);
      const threadsBefore = await page.locator("#thread-list .thread-main").count();
      await page.click("#new-thread");
      await poll(
        async () => await page.locator("#bot-picker").isVisible(),
        { timeout: 10_000, message: "compose-new picker visible" },
      );
      await page.selectOption("#bot-picker", madeBotId);
      await page.fill("#input", "case:text provider ui round");
      await page.press("#input", "Enter");
      await poll(
        async () => (await page.locator("#thread-list .thread-main").count()) === threadsBefore + 1,
        { timeout: 15_000, message: "pinned thread appears" },
      );
      // #107: the row subtitle leads with the bot name (provenance),
      // never the provider/model — the chrome shows bot-or-nothing + age.
      eq(
        await page
          .locator("#thread-list .thread-main", { hasText: "ui-made/" })
          .count(),
        0,
        "row subtitle omits provider/model",
      );

      // The send IS the create: the first message streams end-to-end
      // through the new provider.
      await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
        timeout: 60_000,
        message: "compose-send turn ended",
      });
      const assistant = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
      assert(assistant.some((t) => t.includes("Plain answer")), `assistant turn via ui-made: ${assistant}`);

      // Guard rail (Wave 6 F5): deleting a provider its thread pins
      // never even offers the doomed delete — the confirm asks the
      // registry what still pins it and restructures: "Disable instead"
      // becomes the primary and Delete forever is withheld. Taking it
      // disables the provider (reversible) and closes the confirm with
      // the row intact. (The registry's 409 StillReferenced stays as the
      // API backstop; the UI no longer walks the user into it.)
      await openSettings(page);
      await settingsTab(page, "providers");
      await madeRow.getByRole("button", { name: /^Delete provider / }).click();
      await poll(
        async () =>
          (await madeRow.locator(".confirm-delete").textContent())?.includes(
            "1 thread and 1 bot pin it, so deleting it now is refused",
          ),
        { timeout: 15_000, message: "confirm names the exact pinning counts" },
      );
      eq(
        await madeRow.getByRole("button", { name: /^Delete forever/ }).count(),
        0,
        "doomed delete withheld while referenced",
      );
      await madeRow.getByRole("button", { name: /^Disable instead/ }).click();
      await poll(
        async () =>
          (await madeRow.locator(".badge.off").textContent()) === "disabled",
        { timeout: 15_000, message: "disable-instead landed on pinned provider" },
      );
      await poll(
        async () =>
          !(await madeRow
            .locator(".confirm-delete:not([hidden])")
            .isVisible()
            .catch(() => false)),
        { timeout: 10_000, message: "confirm closed after disable-instead" },
      );
      // Wave 6 F13: the polite notice lives ONLY in the Settings page —
      // nothing is written into the (hidden) chat log, and the state
      // genuinely CLEARS: the notice is visible while Settings is mounted,
      // and a fresh visit finds no stale notice (the view swap alone
      // would prove nothing — cubic PR review).
      eq(
        await page.locator("#settings-status").count(),
        1,
        "notice visible while settings mounted",
      );
      await backToChat(page);
      await openSettings(page);
      await poll(
        async () => (await page.locator("#settings-status").count()) === 0,
        { timeout: 15_000, message: "no stale notice on a fresh settings visit" },
      );

      // The disable-instead above left the provider disabled. A bot is a
      // template so creating a bot pointing at a disabled provider is
      // allowed (201), while starting a THREAD from that bot is refused
      // (400) until the provider is re-enabled.
      await openSettings(page);
      await settingsTab(page, "providers");
      await poll(
        async () => (await madeRow.locator(".badge.off").textContent()) === "disabled",
        { timeout: 15_000, message: "still disabled on return" },
      );
      const disabledBotRes = await page.request.post(`${base}/bots`, {
        data: { name: `disabled-pin-${Date.now()}`, provider: madeId, model: "smart" },
        headers: headers13,
      });
      eq(disabledBotRes.status(), 201, "bot template can reference a disabled provider");
      const disabledBotId = (await disabledBotRes.json()).id;
      const disabledThread = await page.request.post(`${base}/threads`, {
        data: { bot: disabledBotId },
        headers: headers13,
      });
      eq(disabledThread.status(), 400, "disabled provider refuses thread create");
      // Disabling blocks new resolutions, not the already-frozen thread
      // endpoint — the pinned thread keeps streaming either way (the
      // compose-send turn above already ran while enabled; the frozen
      // endpoint is what the next send would ride).
      await madeRow.getByRole("button", { name: /^Re-enable provider / }).click();
      await poll(
        async () => (await madeRow.locator(".badge").count()) === 1,
        { timeout: 15_000, message: "re-enabled provider badge restored" },
      );
      const reThread = await page.request.post(`${base}/threads`, {
        data: { bot: disabledBotId },
        headers: headers13,
      });
      eq(reThread.status(), 201, "re-enabled provider takes thread creates again");
      const reThreadId = (await reThread.json()).id;
      const reThreadGone = await page.request.delete(`${base}/threads/${reThreadId}`, {
        headers: { authorization: `Bearer ${TOKEN}` },
      });
      eq(reThreadGone.status(), 204, "re-enabled test thread cleaned up");
    });

    // -- 17b. bots: create in Settings, start-from-bot, delete keeps the
    // frozen pin (bots plan P1) -----------------------------------------
    await test("bots: create in Settings, start a thread from it, delete unorphan", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      await page.goto(`${base}/`);
      await connected(page);

      // Bots comes first in the settings rail and is the default tab once
      // providers exist. The add form carries the template fields
      // (provider select, model, optional prompt).
      await openSettings(page);
      await poll(async () => await page.locator("#bots-panel").isVisible(), {
        timeout: 10_000,
        message: "bots tab open by default",
      });
      await page.click("#add-bot");
      await page.fill('#add-bot-form input[name="name"]', "Writer");
      await page.fill('#add-bot-form input[name="description"]', "prose drafts");
      await page.fill('#add-bot-form input[name="model"]', "smart");
      await page.fill('#add-bot-form textarea[name="system_prompt"]', "be terse");
      await page.locator('#add-bot-form button[type="submit"]').click();

      const botRow = page.locator("#bots-panel .bot-row", { hasText: "Writer" }).first();
      await poll(async () => await botRow.isVisible(), {
        timeout: 15_000,
        message: "created bot row appears",
      });
      const botId = await botRow.getAttribute("data-bot-id");
      // The row shows the identity line (provider · model) and the
      // explicit prompt preview.
      assert(
        (await botRow.locator(".provider-sub").first().textContent())
          ?.includes("fake · smart"),
        "bot row identity line",
      );
      const botsApi = await (
        await page.request.get(`${base}/bots`, { headers })
      ).json();
      const made = botsApi.bots.find((b) => b.id === botId);
      eq(made.name, "Writer", "created bot in API");
      eq(made.system_prompt, "be terse", "bot prompt in API");

      // Back to chat: the COMPOSER carries the bot picker (compose-new
      // mode — no thread selected). Type the draft FIRST, then pick the
      // bot — changing your mind about the bot never touches the text.
      await backToChat(page);
      await page.click("#new-thread");
      await poll(
        async () => await page.locator("#bot-picker").isVisible(),
        { timeout: 10_000, message: "compose-new picker visible" },
      );
      await page.fill("#input", "case:hello writer");
      await page.selectOption("#bot-picker", botId);
      eq(
        await page.inputValue("#input"),
        "case:hello writer",
        "the draft survives the bot change",
      );
      const threadsBefore = await page.locator("#thread-list .thread-main").count();
      const beforeIds = new Set(
        (await (await page.request.get(`${base}/threads`, { headers })).json()).threads.map((s) => s.id),
      );
      // The send IS the create: the draft starts the thread and becomes
      // its first message (the turn streams via the fake gateway).
      await page.press("#input", "Enter");
      await poll(
        async () =>
          (await page.locator("#thread-list .thread-main").count())
            === threadsBefore + 1,
        { timeout: 15_000, message: "bot-sourced thread appears" },
      );
      await poll(() => page.locator("#send").evaluate((el) => !el.disabled), {
        timeout: 60_000,
        message: "compose-send turn ended",
      });
      // The API agrees: identify the created thread precisely (a diff
      // against the pre-create snapshot), so every later assertion — row
      // subtitle, provenance drop, frozen pin — is about THIS thread,
      // not any other smart-model row.
      const threadsApi = await (
        await page.request.get(`${base}/threads`, { headers })
      ).json();
      const madeThread = threadsApi.threads.find((s) => !beforeIds.has(s.id));
      assert(madeThread, "bot-sourced thread in API");
      eq(madeThread.bot_id, botId, "thread summary carries bot_id");
      // The row subtitle leads with the bot name (provenance), then the
      // age — #107 dropped the frozen pin from the chrome.
      const botThreadRow = page.locator(
        `#thread-list .thread-row[data-thread-id="${madeThread.id}"]`,
      );
      await poll(async () => await botThreadRow.isVisible(), {
        timeout: 10_000,
        message: "thread subtitle leads with bot provenance",
      });
      assert(
        (await botThreadRow.innerText()).includes("Writer · "),
        "row subtitle leads with the bot name",
      );
      // The draft auto-titled the thread at the send boundary.
      assert(
        (await botThreadRow.innerText()).includes("case:hello writer"),
        "row title is the first message",
      );

      // Delete the bot (two-step, unguarded): the thread keeps its
      // frozen pin, and the provenance name falls away from the row.
      // The bots tab is still the active one in this connection's
      // settings state, but switching again is idempotent.
      await openSettings(page);
      await settingsTab(page, "bots");
      await botRow.getByRole("button", { name: /^Delete bot / }).click();
      await botRow
        .getByRole("button", { name: /^Delete forever/ })
        .click();
      await poll(async () => !(await botRow.isVisible().catch(() => false)), {
        timeout: 15_000,
        message: "bot row gone after delete",
      });
      await backToChat(page);
      // Provenance is display-side self-healing: the summary's pointer
      // stays stale until a rehydrate (the store's FK SET NULL), so the
      // assertions are the surviving thread's frozen pin (API) and its
      // row showing the age-only subtitle (display).
      await poll(
        async () => {
          const api = await (
            await page.request.get(`${base}/threads`, { headers })
          ).json();
          const kept = api.threads.find((s) => s.id === madeThread.id);
          const rowText = await botThreadRow.innerText().catch(() => "");
          return (
            !!kept
            && kept.provider_id === madeThread.provider_id
            && kept.model === madeThread.model
            && rowText.includes("case:hello writer")
            && !rowText.includes("Writer · ")
          );
        },
        { timeout: 15_000, message: "thread keeps pin, provenance name gone",
        },
      );
      // The compose picker drops the deleted bot too (the picker re-aim
      // rule, bot edition): its option is gone on the next load.
      await page.click("#new-thread");
      await poll(
        async () => {
          const options = await page.$$eval("#bot-picker option", (els) =>
            els.map((e) => e.value),
          );
          return !options.includes(botId);
        },
        { timeout: 15_000, message: "picker drops the deleted bot" },
      );
      // Leave the client freshly connected on the server's current
      // truth (the utility test below reads the sidebar this page
      // leaves behind; a reload guarantees a fresh thread list with
      // every existing row's chips, regardless of what this test's
      // create/delete churn touched).
      await page.goto(`${base}/`);
      await connected(page);
    });

    // -- 17c. bots P3c: bot-to-bot relay (bot_message) -------------------
    // Alpha's thread — created FROM bot Alpha, so its toolset is the
    // human default PLUS bot_message — relays a note to bot Beta: the
    // fake gateway scripts the bot_message call, Alpha's turn receives
    // the receipt, and Beta's DM thread gains the authored user turn
    // (the From prefix rides the message bytes) and completes a plain
    // turn. The gateway's recorded request bodies are the model-visible
    // ground truth (issue #97's e2e smoke).
    await test("bots: bot-to-bot relay delivers an authored user turn", async () => {
      // The shared rig (see relayRig): bots, parent thread, relay send,
      // channel discovery + settle, children-first cleanup.
      const { betaId, alphaThread, betaThread, settled, note, cleanup } =
        await relayRig("Relay", "relay-note-123");
      try {
        eq(
          settled.summary?.bot_id ?? null,
          betaId,
          "the channel hangs off Beta's provenance",
        );

        // Model-visible bytes: the gateway records raw request strings, so
        // parse them. Beta's recorded request carries the authored user
        // line — the From prefix names the sender and Alpha's thread, so
        // Beta can reply by addressing it precisely.
        const bodies = services.requests.map((r) => {
          try {
            return JSON.parse(r.body);
          } catch {
            return {};
          }
        });
        const betaMessages = bodies
          .map((body) => body?.messages ?? [])
          .find((messages) =>
            messages.some(
              (m) =>
                m.role === "user" &&
                String(m.content).startsWith(
                  `From RelayAlpha (thread ${alphaThread}): `,
                ),
            ),
          );
        assert(betaMessages, "Beta's turn carried the authored line to the model");
        const authored = betaMessages.find(
          (m) =>
            m.role === "user" && String(m.content).includes(note),
        );
        assert(
          authored &&
            authored.content.endsWith(
              "(reply via the bot_message tool with to \"" +
                alphaThread +
                "\" — a plain reply stays in this thread and never reaches the sender)",
            ),
          "authored line is the From prefix, the tool's text, and the reply hint",
        );
        // Beta's envelope carries its own (bot-default) toolset.
        const betaBody = bodies.find(
          (body) => (body?.messages ?? []) === betaMessages,
        );
        assert(
          betaBody?.tools?.some((t) => t.function?.name === "bot_message"),
          "bot thread envelope includes bot_message",
        );

        // Alpha's follow-up request carries the delivery receipt as the
        // tool result — naming Beta's thread (where the reply conversation
        // lives) — and round 2 answered after it.
        const receipt = bodies
          .flatMap((body) => body?.messages ?? [])
          .find(
            (m) =>
              m.role === "tool" &&
              String(m.content).includes("delivered to RelayBeta in thread"),
          );
        assert(receipt, "receipt landed as Alpha's tool result");
        const receiptThread = /thread (s\d+)/.exec(receipt.content)?.[1];
        eq(receiptThread, betaThread, "receipt names the DM thread");

        // Display proof (issue #122): in the UI the authored line folds up
        // as a bot chip instead of reading as the user's own bubble. The
        // channel is never a sidebar row (second-class), so the browser
        // reaches it through the parent's thread info pane — the pane
        // row navigates the main chat area to the channel, exercising
        // the replay path. The live path renders the same UserEcho shape
        // (nexus/ui bot_turn, pinned offline in ui_test). Collapsed by
        // default, the summary names the sender, the body carries the
        // note, and no plain user bubble renders for it.
        await page.goto(`${base}/`);
        await connected(page);
        await page
          .locator(
            `#thread-list .thread-row[data-thread-id="${alphaThread}"] .thread-main`,
          )
          .click();
        await page.locator("#info-btn").waitFor({ timeout: 15_000 });
        await page.locator("#info-btn").click();
        const paneRow = page.locator(
          `.info-pop .ch[data-thread-id="${betaThread}"]`,
        );
        await paneRow.waitFor({ timeout: 15_000 });
        await paneRow.click();
        const botChip = page.locator("details.turn.bot");
        await botChip.waitFor({ timeout: 15_000 });
        const chip = await botChip.evaluate((el) => ({
          open: el.open,
          summary: el.querySelector("summary")?.textContent ?? "",
          age: el.querySelector("summary time.ts")?.textContent ?? "",
          body: el.querySelector(".bot-body")?.textContent ?? "",
        }));
        eq(chip.open, false, "bot chip renders collapsed");
        assert(
          chip.summary.includes("RelayAlpha"),
          `chip summary names the sender: ${chip.summary}`,
        );
        assert(
          chip.age.trim().length > 0,
          `chip summary carries the message age: "${chip.age}"`,
        );
        assert(
          chip.body.includes(note),
          `chip body carries the note: ${chip.body}`,
        );
        eq(
          await page.locator(".turn.user").count(),
          0,
          "the authored line is not a plain user bubble",
        );
      } finally {
        await cleanup();
      }
    });

    // -- 17d. bot channels Phase 2: the thread info pane drives channel
    // navigation ----------------------------------------------
    // Same relay rig, pane-shaped UI proof (bot-channels plan Phase 2):
    // the parent thread's header badge appears once the Channels ask
    // lands, the pane lists Beta's channel with its ↳ label, clicking
    // the row navigates the main chat area to the channel transcript
    // (selection-without-listing — the sidebar highlights the PARENT and
    // never lists the channel), the breadcrumb + composer hint mark the
    // channel view, and the crumb returns to the parent. The offline
    // ui_test pins the render shapes; this pins the live loop: the ask
    // riding the connect cascade, the replay through the ordinary Join
    // machinery, and the CSS being actually loaded.
    await test("bots: the thread info pane navigates per-parent channels", async () => {
      // The shared rig (see relayRig): bots, parent thread, relay send,
      // channel discovery + settle, children-first cleanup.
      const { alphaThread, betaThread, note, cleanup } = await relayRig(
        "Pane",
        "pane-note-9",
      );
      try {

        // The UI, on the parent: select Alpha's thread and wait for the
        // badge — proof the Channels ask rode the connect cascade.
        await page.goto(`${base}/`);
        await connected(page);
        await page
          .locator(
            `#thread-list .thread-row[data-thread-id="${alphaThread}"] .thread-main`,
          )
          .click();
        const badge = page.locator("#info-btn");
        await badge.waitFor({ timeout: 15_000 });
        // Wave 2 (F24): parent threads surface idle channel count quietly on
        // `#info-btn` instead of a permanent `#hint-parent` footer strip.
        eq(
          await page.locator("#hint-parent").count(),
          0,
          "permanent parent composer boilerplate removed",
        );
        eq(
          await badge.locator(".n.idle").textContent(),
          "1",
          "idle channel count surfaces on Info button",
        );

        // Open the pane: one row, Beta's channel, ↳ label + age + chevron.
        await badge.click();
        const paneRow = page.locator(
          `.info-pop .ch[data-thread-id="${betaThread}"]`,
        );
        await paneRow.waitFor({ timeout: 15_000 });
        const rowText = await paneRow.textContent();
        assert(
          rowText.includes("↳ PaneBeta"),
          `row names the target bot: "${rowText}"`,
        );
        assert(rowText.includes("›"), `row carries the chevron: "${rowText}"`);
        eq(
          await page.locator(".info-pop .ch").count(),
          1,
          "exactly the one channel row",
        );

        // Selection-without-listing: the row navigates the main chat area
        // to the channel; the pane closes; the sidebar highlights the
        // PARENT and never lists the channel.
        await paneRow.click();
        await page
          .locator("#crumb")
          .waitFor({ timeout: 15_000 });
        eq(
          await page.locator("#layout").getAttribute("data-selected"),
          betaThread,
          "channel selected into the main chat area",
        );
        eq(
          await page.locator(".info-pop").count(),
          0,
          "pane closed on navigation",
        );
        eq(
          await page
            .locator(
              `#thread-list .thread-row.selected[data-thread-id="${alphaThread}"]`,
            )
            .count(),
          1,
          "parent row carries the highlight",
        );
        eq(
          await page.locator(`#thread-list .thread-row[data-thread-id="${betaThread}"]`).count(),
          0,
          "channel is not a sidebar row",
        );
        const crumb = await page.locator("#crumb").textContent();
        assert(crumb.startsWith("‹ "), `breadcrumb reads as back: "${crumb}"`);
        const hint = await page.locator("#hint-child").textContent();
        assert(
          hint.includes("bot channel of"),
          `composer hint names the parent context: "${hint}"`,
        );

        // The channel transcript is the real thing through the ordinary
        // replay path: Alpha's authored line renders as the collapsed bot
        // chip (the same shape the sidebar-joined channel renders).
        const botChip = page.locator("details.turn.bot");
        await botChip.waitFor({ timeout: 15_000 });
        const body = await botChip.evaluate(
          (el) => el.querySelector(".bot-body")?.textContent ?? "",
        );
        assert(body.includes("pane-note-9"), "chip body carries the note");

        // The crumb returns to the parent.
        await page.locator("#crumb").click();
        await poll(
          async () =>
            (await page.locator("#layout").getAttribute("data-selected")) ===
            alphaThread
              ? true
              : null,
          { timeout: 15_000, interval: 250, message: "crumb re-selects the parent" },
        );

        // Back/forward across a CHANNEL entry: the channel's url owns a
        // history entry (selection-without-listing pushes real urls),
        // but no sidebar row exists for it — the popstate click cannot
        // serve it, so the retry's expiry falls back to a full load of
        // the entry's url, which Flags.thread resolves (the pane path
        // re-marks breadcrumb + highlight). Forward to the channel and
        // land back in it.
        // Back from the parent lands on the CHANNEL entry — but no
        // sidebar row exists for it, so the popstate click cannot serve
        // it: the retry's expiry falls back to a full load of the
        // entry's url, which Flags.thread resolves (crumb + parent
        // highlight restored through the pane path).
        await page.goBack();
        await poll(
          async () =>
            (await page.locator("#layout").getAttribute("data-selected")) ===
            betaThread
              ? true
              : null,
          {
            timeout: 20_000,
            interval: 500,
            message: "back to the channel entry loads the channel (reload fallback)",
          },
        );
        await page.locator("#crumb").waitFor({ timeout: 15_000 });
        // Forward returns to the parent entry — an ordinary row, served
        // by the popstate click.
        await page.goForward();
        await poll(
          async () =>
            (await page.locator("#layout").getAttribute("data-selected")) ===
            alphaThread
              ? true
              : null,
          { timeout: 15_000, interval: 250, message: "forward returns to the parent" },
        );
      } finally {
        await cleanup();
      }
    });

    // -- 17e. tui-pairing Phase C: the info pane mints pairing URLs -----
    // The pane's Environments section against the workspace-rooted
    // instance: the creation roster row is what the section re-derives
    // from (the newest roster row wins — the server's own hydration
    // rule), the mint renders the ONE-TIME URL with the copy control and
    // the expiry countdown, the REAL public exchange redeems the code
    // from the DOM (no auth — the code is the auth), and revoke kills
    // both the row and the display, dead-code verified against the
    // merged 404. Hostile-text rendering of roster rows is pinned
    // offline (ui_test); existing selectors are untouched by the badge
    // reachability change (the pane renders for every selection now).
    await test("pairing: the info pane mints a pairing URL, exchanges, revokes", async () => {
      // Threads are bot-only (the create shape is {"bot": id}); the bot
      // must exist on the PAIR instance (registries never sync), so this
      // one can't ride the shared createBotThread helper.
      const pairBot = await createBot("smart", "pair-bot", pairBase);
      const created = await page.request.post(`${pairBase}/threads`, {
        headers: { authorization: `Bearer ${TOKEN}` },
        data: { bot: pairBot },
      });
      eq(created.status(), 201, "env thread created on the workspace instance");
      const thread = await created.json();

      try {
        await ensureLoggedIn(page, pairBase);
        await page.goto(`${pairBase}/`);
        await connected(page);
        await page
          .locator(
            `#thread-list .thread-row[data-thread-id="${thread.id}"] .thread-main`,
          )
          .click();
        // The badge renders for every selection (Phase C); open the pane.
        await page.locator("#info-btn").click();
        const mintBtn = page.locator("#pair-tui");
        await mintBtn.waitFor({ timeout: 15_000 });
        const roster = await page
          .locator(".info-pop .env-row")
          .first()
          .textContent();
        assert(
          roster.includes("workspace") && roster.includes("local workspace"),
          `roster row renders: "${roster}"`,
        );

        // Mint: the URL (the DISPLAY is one-time — the server stores
        // only the hash; the grant itself stays multi-use until expiry
        // or revocation), origin-corrected by pairing_js to the
        // BROWSING origin; code shape is 32 random bytes, URL-safe
        // base64 (43 chars, no padding).
        await mintBtn.click();
        const url = page.locator("#pair-url");
        await url.waitFor({ timeout: 15_000 });
        await poll(
          async () =>
            /\/pair\/[A-Za-z0-9_-]{43}$/.test(await url.textContent()),
          {
            timeout: 15_000,
            interval: 200,
            message: "pairing URL rendered (origin-corrected)",
          },
        );
        const code = await url.getAttribute("data-pair-url");
        assert(/^[A-Za-z0-9_-]{43}$/.test(code), `code shape: "${code}"`);
        eq(await page.locator("[data-pair-copy]").count(), 1, "copy button");
        const expiry = await page.locator("[data-expires]").textContent();
        assert(expiry.includes("expires in"), `expiry countdown: "${expiry}"`);

        // The REAL exchange with the DOM's code: no auth header — the
        // code is the auth — and the answer carries the pinned thread.
        // The node name is unique PER RUN: rows now CASCADE with their
        // thread (per-thread node names), so a static name would be
        // fine too — the Date.now() suffix just keeps runs independent
        // if a cleanup ever skips.
        const nodeName = `browser-pair-${Date.now()}`;
        const exchange = await page.request.post(`${pairBase}/nodes/pair`, {
          data: { code, name: nodeName },
        });
        eq(exchange.status(), 201, "public exchange accepted the minted code");
        const paired = await exchange.json();
        eq(paired.thread_id, thread.id, "exchange answers the pinned thread");
        assert(
          typeof paired.token === "string" && paired.token.length >= 40,
          "token answered ONCE, at exchange",
        );

        // The grants list reflects the exchange on the NEXT pane open
        // (the open re-asks; the use_count bump was a route-side
        // best-effort write this client never saw mid-session). Close
        // through the pane's own close control — the hit layer covers
        // the badge while the pane is up.
        await page.locator(".info-pop .close").click();
        await page.locator("#info-btn").click();
        await poll(
          async () =>
            (await page.locator(".info-pop .grant-row").textContent()).includes(
              "paired 1 TUI",
            ),
          {
            timeout: 15_000,
            interval: 250,
            message: "grant row shows the exchange's paired count",
          },
        );
        // "Shown once" is literal: the pane CLOSE retired the one-time
        // URL display — the server-component model outlives the pane,
        // and without the clear the live credential would re-render on
        // every reopen for the whole /ws connection.
        eq(await page.locator("#pair-url").count(), 0, "pane close retired the URL");
        eq(await page.locator("#pair-tui").count(), 1, "mint button is back");

        // Revoke (Wave 5 F6): inline 2-step confirmation (Revoke -> Revoke now)
        // deletes the grant row and re-reads — the row goes, and the one-time
        // display drops with it (a dead code must not linger; the grant was
        // single-redeemable here only because the test revokes it, never
        // because grants are single-use).
        await page.locator("[data-revoke-grant]").click();
        const confirmRevoke = page.locator(".confirm-revoke [data-revoke-grant]");
        await confirmRevoke.waitFor({ timeout: 15_000 });
        await confirmRevoke.click();
        await poll(
          async () =>
            (await page.locator(".info-pop .grant-row").count()) === 0,
          { timeout: 15_000, interval: 200, message: "grant row gone" },
        );
        eq(await page.locator("#pair-url").count(), 0, "display dropped");

        // The revoked code is dead: the merged unknown/expired 404 (the
        // route must not become a code oracle).
        const after = await page.request.post(`${pairBase}/nodes/pair`, {
          data: { code, name: `${nodeName}-2` },
        });
        eq(after.status(), 404, "revoked code answers the merged 404");
      } finally {
        // The thread delete cascades its grant AND the node row (a
        // credential is bound to its thread — node_thread_id_fkey).
        await page.request.delete(`${pairBase}/threads/${thread.id}`, {
          headers: { authorization: `Bearer ${TOKEN}` },
        });
      }
    });

    // -- 18. utility tags: model title + tags land as inert chips --------
    // The ui-made thread's first exchange (providers test, above) armed
    // its utility attempt, and nothing manual ever touched that row, so
    // the two-line reply applies through the open auto path: line 1
    // upgrades the title, line 2 lands as tag chips — including a
    // <script> payload tag, which must render as an inert TEXT node
    // (hostile-text contract; utility-tags plan §3.8). The parser
    // normalizes to kebab-case, truncates each tag at 24 chars, and
    // keeps at most 2 corpus-absent tags (the K cap — every existing
    // tag here is a singleton below the corpus frequency floor), so the
    // landing set is exactly the truncated script payload plus "login".
    await test("utility: model title and tags land as inert chips", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      const tagged = await poll(
        async () => {
          const threads = (
            await (await page.request.get(`${base}/threads`, { headers })).json()
          ).threads;
          return threads.find((s) => s.title === "Fix login redirect loop") ?? false;
        },
        { timeout: 30_000, message: "utility title applied" },
      );
      eq(tagged.title_source, "auto", "model title applied through the auto path");
      eq(
        JSON.stringify(tagged.tags),
        JSON.stringify(["<script>alert('utility-t", "login"]),
        `model tags landed: ${tagged.tags}`,
      );
      // The sidebar learns about the apply from a MetaUpdated broadcast —
      // which only reaches clients joined to the thread — or from a fresh
      // threads load. The bots test's trailing reload raced this apply
      // (the branch was still held when it re-read the list), so re-load
      // now that the API confirms it and read the chips from a list that
      // cannot be stale.
      await page.goto(`${base}/`);
      await connected(page);
      // Chips render as text nodes: textContent carries the payload
      // verbatim, innerHTML carries it ESCAPED (no markup was parsed),
      // and no script element exists anywhere inside the component's
      // shadow root — where rendered model output lives.
      const row = page.locator(`.thread-row[data-thread-id="${tagged.id}"]`);
      await poll(async () => (await row.locator(".tag-chip").count()) === 2, {
        timeout: 10_000,
        message: "model tag chips in sidebar",
      });
      const chips = await row.locator(".tag-chip").evaluateAll((els) =>
        els.map((el) => ({ text: el.textContent, html: el.innerHTML })),
      );
      eq(chips[0].text, "<script>alert('utility-t", "hostile tag rendered as text");
      assert(
        chips[0].html.includes("&lt;script&gt;"),
        `hostile tag escaped in innerHTML: ${chips[0].html}`,
      );
      eq(chips[1].text, "login", "plain tag chip");
      const shadowScripts = await page.evaluate(
        () =>
          document
            .querySelector("lustre-server-component")
            ?.shadowRoot?.querySelectorAll("script").length ?? -1,
      );
      eq(shadowScripts, 0, "no script elements inside the component view");
    });

    // -- 18b. url bar mirrors the selection ---------------------------------
    // thread_js (page shell): the address bar names the selected thread
    // (/threads/<id> — the RESTful app view), user-driven switches push
    // history entries, popstate re-opens the named thread through the
    // same Select path a real click uses, and a pasted link (fresh
    // context, no storage) boots straight into the named thread.
    await test("url: address bar follows the selection; links share; back/forward walks history", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      const made1 = await createBotThread("smart", "url-bot-1");
      const made2 = await createBotThread("fast", "url-bot-2");
      const t1 = made1.thread;
      const t2 = made2.thread;
      try {
        // An API-side create is invisible to a running client (the list
        // refreshes on own creates and joined broadcasts only), so reload
        // to fetch a fresh list. The boot restores this tab's stored
        // selection and rewrites the load entry — exactly the baseline
        // the assertions below start from.
        await page.goto(`${base}/`);
        await connected(page);
        const row1 = page.locator(
          `#thread-list .thread-row[data-thread-id="${t1.id}"] .thread-main`,
        );
        const row2 = page.locator(
          `#thread-list .thread-row[data-thread-id="${t2.id}"] .thread-main`,
        );
        await poll(async () => (await row1.count()) === 1 && (await row2.count()) === 1, {
          timeout: 15_000,
          message: "new rows in sidebar",
        });

        // The address bar already names the current selection: the
        // utility test's plain reload restored it from storage and the
        // boot write rewrote the load entry (replaceState, no push).
        const at = (id) => new URL(page.url()).pathname === `/threads/${id}`;
        const id0 = await selectedId(page);
        assert(id0, "a thread is selected");
        assert(at(id0), `url names the selection: ${page.url()}`);

        // A user-driven switch pushes a fresh history entry.
        await row1.click();
        await poll(async () => (await selectedId(page)) === t1.id, {
          timeout: 15_000,
          message: "t1 selected",
        });
        await poll(async () => at(t1.id), {
          timeout: 15_000,
          message: "url follows t1",
        });
        await row2.click();
        await poll(async () => (await selectedId(page)) === t2.id, {
          timeout: 15_000,
          message: "t2 selected",
        });
        await poll(async () => at(t2.id), {
          timeout: 15_000,
          message: "url follows t2",
        });

        // Back re-opens t1: popstate drives the server's Select path
        // through a synthetic click on the row (subscribe + replay), and
        // the url is never rewritten on the way.
        await page.goBack();
        await poll(async () => (await selectedId(page)) === t1.id, {
          timeout: 15_000,
          message: "back re-opened t1",
        });
        assert(at(t1.id), `back lands on t1's url: ${page.url()}`);
        await page.goForward();
        await poll(async () => (await selectedId(page)) === t2.id, {
          timeout: 15_000,
          message: "forward re-opened t2",
        });

        // Back to a row the sidebar currently HIDES: with a non-matching
        // tag filter, t1's row is not in the DOM, so the popstate handler
        // clears the filter first and clicks the row when it renders.
        await page.fill("#tag-filter", "zzz-no-match");
        await poll(async () => !(await row1.isVisible()), {
          timeout: 10_000,
          message: "t1 hidden by the filter",
        });
        await page.goBack();
        await poll(async () => (await selectedId(page)) === t1.id, {
          timeout: 15_000,
          message: "back un-hid and re-opened t1",
        });
        eq(
          await page.locator("#tag-filter").inputValue(),
          "",
          "fallback cleared the filter",
        );

        // A pasted link boots into exactly the named thread — the page
        // url names it and must OUTRANK the tab's stored selection, so
        // the peer context is seeded with a competing storage entry
        // (t2) before the /threads/t1 navigation. The RESTful path form
        // is the primary shape; a legacy ?thread= link must keep working
        // AND upgrade to the path form once its thread is live.
        const peer = await browser.newContext({ viewport: { width: 1280, height: 900 } });
        const ppage = await peer.newPage();
        track(ppage);
        const legacy = await browser.newContext({ viewport: { width: 1280, height: 900 } });
        const lpage = await legacy.newPage();
        track(lpage);
        try {
          // Seed a competing stored selection: load the app plainly, wait
          // for its auto-selection to settle into storage, then overwrite
          // it with t2. The /threads/t1 navigation below may only open t1
          // if the url beats storage.
          await ensureLoggedIn(ppage, base);
          await ppage.goto(`${base}/`);
          await connected(ppage);
          await poll(async () => {
            const sel = await selectedId(ppage);
            return sel !== "" && (await ppage.evaluate(() => sessionStorage.getItem("nexus.thread"))) === sel;
          }, { timeout: 15_000, message: "peer context selection settled into storage" });
          await ppage.evaluate((id) => sessionStorage.setItem("nexus.thread", id), t2.id);
          await ppage.goto(`${base}/threads/${t1.id}`);
          await connected(ppage);
          await poll(async () => (await selectedId(ppage)) === t1.id, {
            timeout: 15_000,
            message: "pasted link opened t1 over the stored t2",
          });
          eq(new URL(ppage.url()).pathname, `/threads/${t1.id}`, "pasted path url kept");

          // Legacy link: opens the same thread, and the first url write
          // (the stamp-clearing in-place rewrite) upgrades the address.
          await ensureLoggedIn(lpage, base);
          await lpage.goto(`${base}/?thread=${t1.id}`);
          await connected(lpage);
          await poll(async () => (await selectedId(lpage)) === t1.id, {
            timeout: 15_000,
            message: "legacy link opened t1",
          });
          await poll(async () => new URL(lpage.url()).pathname === `/threads/${t1.id}`, {
            timeout: 15_000,
            message: "legacy link upgraded to path form",
          });
          assert(!new URL(lpage.url()).searchParams.has("thread"), "legacy param dropped");
        } finally {
          await peer.close();
          await legacy.close();
        }

        // Restore the suite's working selection.
        await page
          .locator(`#thread-list .thread-row[data-thread-id="${id0}"] .thread-main`)
          .click();
        await poll(async () => (await selectedId(page)) === id0, {
          timeout: 15_000,
          message: "original selection restored",
        });
      } finally {
        // Suite cleanup is load-bearing (a shared database): a silent
        // failure here would leak threads into every later run.
        const gone1 = await page.request.delete(`${base}/threads/${t1.id}`, { headers });
        eq(gone1.status(), 204, "t1 deleted");
        const gone2 = await page.request.delete(`${base}/threads/${t2.id}`, { headers });
        eq(gone2.status(), 204, "t2 deleted");
        const botGone1 = await page.request.delete(`${base}/bots/${made1.botId}`, { headers });
        eq(botGone1.status(), 204, "url bot 1 deleted");
        const botGone2 = await page.request.delete(`${base}/bots/${made2.botId}`, { headers });
        eq(botGone2.status(), 204, "url bot 2 deleted");
      }
    });

    // -- 18c. faults: mid-stream disconnect rollback & 429 retry prefix -----
    // Verification plan Phase 2: prove that upstream stream drops roll back
    // uncommitted UI lines while keeping committed history intact, and that
    // HTTP 429 errors render cleanly and let a retry resend a byte-identical
    // request prefix.
    await test("faults: mid-stream disconnect rolls back; 429 renders error and retry preserves prefix", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      const made = await createBotThread("smart", "fault-bot");
      const faultThread = made.thread;
      services.setRateLimitFail(true);
      try {
        await page.goto(`${base}/threads/${faultThread.id}`);
        await connected(page);
        await poll(async () => (await selectedId(page)) === faultThread.id, {
          timeout: 15_000,
          message: "fault thread selected",
        });

        // 1. Committed baseline turn.
        const baselinePrompt = "case:text baseline before faults";
        await sendAndWaitIdle(page, baselinePrompt);
        eq(await page.locator(".turn.user").count(), 1, "baseline user bubble");
        eq(await page.locator(".turn.assistant").count(), 1, "baseline assistant bubble");
        const baselineReq = services.requests.findLast(
          (r) =>
            r.url === "/v1/chat/completions" &&
            !r.body.includes(UTILITY_DELTA) &&
            r.body.includes(baselinePrompt),
        );
        assert(baselineReq, "recorded baseline chat request");

        // 2. Mid-stream disconnect: partial tokens stream, TCP drops without
        //    [DONE] -> UI surfaces `.note.err` and rolls back uncommitted
        //    lines while keeping the committed baseline intact (and durable).
        await page.fill("#input", "case:disconnect drop mid-stream");
        await page.press("#input", "Enter");
        await poll(
          async () => {
            const notes = await page.locator(".note.err").allTextContents();
            const idle = await page.locator("#send").evaluate((el) => !el.disabled);
            return idle && notes.some((n) => n.includes("turn failed:"));
          },
          { timeout: 30_000, message: "disconnect surfaced turn-failed note and re-enabled send" },
        );
        // Live rollback contract (AGENTS.md + ui.gleam): a failed turn rolls
        // back to the user line — the partial assistant bubble is discarded
        // while the user line remains visible above the error note, and
        // nothing commits server-side (proved by reload below).
        const assistantsAfterDrop = await page.locator(".turn.assistant").allTextContents();
        eq(assistantsAfterDrop.length, 1, "partial disconnect assistant bubble rolled back");
        assert(
          assistantsAfterDrop.every((t) => !t.includes("Partial uncommitted")),
          `partial disconnect text rolled back: ${assistantsAfterDrop}`,
        );
        assert(
          assistantsAfterDrop.some((t) => t.includes("Plain answer")),
          `baseline assistant kept after disconnect: ${assistantsAfterDrop}`,
        );
        // Reload proves the partial disconnect output never persisted: the
        // user prompt committed at Send (preserving prefix monotonicity),
        // while the failed turn's assistant output rolled back completely.
        await page.reload();
        await connected(page);
        await poll(async () => (await selectedId(page)) === faultThread.id, {
          timeout: 15_000,
          message: "fault thread re-opened after disconnect reload",
        });
        await poll(async () => (await page.locator(".turn.user").count()) === 2, {
          timeout: 15_000,
          message: "baseline + disconnect user prompts replayed after reload",
        });
        const assistantsAfterReload = await page.locator(".turn.assistant").allTextContents();
        eq(assistantsAfterReload.length, 1, "only baseline assistant persisted after disconnect");
        assert(
          assistantsAfterReload[0].includes("Plain answer"),
          `baseline assistant replayed after disconnect: ${assistantsAfterReload}`,
        );

        // 3. Non-200 / HTTP 429 rate-limit error: renders cleanly with status
        //    + body snippet and commits no assistant output.
        const rateLimitPrompt = "case:ratelimit transient 429 retry";
        const reqsBefore429 = services.requests.length;
        await page.fill("#input", rateLimitPrompt);
        await page.press("#input", "Enter");
        await poll(
          async () => {
            const notes = await page.locator(".note.err").allTextContents();
            const idle = await page.locator("#send").evaluate((el) => !el.disabled);
            return (
              idle &&
              notes.some(
                (n) => n.includes("429") && n.includes("rate limit exceeded"),
              )
            );
          },
          { timeout: 30_000, message: "429 rate-limit error rendered cleanly" },
        );
        eq(await page.locator(".turn.assistant").count(), 1, "no assistant line on 429 failure");
        const failed429Req = services.requests
          .slice(reqsBefore429)
          .find(
            (r) =>
              r.url === "/v1/chat/completions" &&
              !r.body.includes(UTILITY_DELTA) &&
              r.body.includes(rateLimitPrompt),
          );
        assert(failed429Req, "recorded failed 429 chat request");
        assert(
          extendsRequest(baselineReq.body, failed429Req.body),
          "429 request extends committed baseline prefix byte-for-byte",
        );

        // 4. Retry after the 429 clears: succeeds AND extends the prior
        //    request's prefix byte-for-byte (never mutating earlier messages).
        services.setRateLimitFail(false);
        const reqsBeforeRetry = services.requests.length;
        await sendAndWaitIdle(page, rateLimitPrompt);
        const assistantsAfterRetry = await page.locator(".turn.assistant").allTextContents();
        assert(
          assistantsAfterRetry.some((t) => t.includes("Recovered after rate limit")),
          `retry answer rendered: ${assistantsAfterRetry}`,
        );
        const retryReq = services.requests
          .slice(reqsBeforeRetry)
          .find(
            (r) =>
              r.url === "/v1/chat/completions" &&
              !r.body.includes(UTILITY_DELTA) &&
              r.body.includes(rateLimitPrompt),
          );
        assert(retryReq, "recorded retry chat request");
        assert(
          extendsRequest(failed429Req.body, retryReq.body),
          "retry after 429 extends the failed request prefix byte-for-byte",
        );
        assert(
          extendsRequest(baselineReq.body, retryReq.body),
          "retry extends committed baseline request prefix byte-for-byte",
        );
        // Reload proves only the two completed assistant replies persisted
        // (neither the mid-stream disconnect nor the 429 committed partial text).
        await page.reload();
        await connected(page);
        await poll(async () => (await page.locator(".turn.assistant").count()) === 2, {
          timeout: 15_000,
          message: "baseline + recovered assistant turns replayed after reload",
        });
        eq(await page.locator(".turn.user").count(), 4, "all four sent user prompts persisted");
      } finally {
        services.setRateLimitFail(true);
        // Non-throwing cleanup so a cleanup hiccup never masks the original
        // test failure inside `try`.
        const gone = await page.request
          .delete(`${base}/threads/${faultThread.id}`, { headers })
          .catch(() => null);
        const botGone = await page.request
          .delete(`${base}/bots/${made.botId}`, { headers })
          .catch(() => null);
        if (gone?.status() !== 204 || botGone?.status() !== 204) {
          console.warn(
            `fault-test cleanup incomplete: thread=${gone?.status() ?? "err"} bot=${botGone?.status() ?? "err"}`,
          );
        }
      }
    });

    // -- 18d. context monitoring & compaction (context-compaction plan) -----
    // Covers the plan's full browser contract: live usage pill + tooltip,
    // `/compact <focus>` slash command, inline `<details>` divider (hostile
    // text + CoT isolation), cache-compatible request-prefix preservation on
    // the summarization call, compacted active window on the next turn,
    // `GET /threads/<id>/state` parity, and page-reload fidelity.
    await test("context: usage pill, /compact <focus>, divider rendering, prefix preservation, and reload", async () => {
      const headers = { authorization: `Bearer ${TOKEN}` };
      const made = await createBotThread("smart", "compact-bot", {
        context_window: 4096,
      });
      const compactThread = made.thread;
      try {
        await page.goto(`${base}/threads/${compactThread.id}`);
        await connected(page);
        await poll(async () => (await selectedId(page)) === compactThread.id, {
          timeout: 15_000,
          message: "compaction thread selected",
        });

        // Empty budgeted thread already shows its frozen 4.1k context window.
        await poll(
          async () => (await page.locator("#context-usage").count()) === 1,
          { timeout: 10_000, message: "usage pill visible on budgeted thread" },
        );
        const initialPill = (await page.locator("#context-usage").textContent())?.trim() ?? "";
        assert(
          initialPill.includes("/ 4.1k"),
          `initial pill shows 4.1k budget: ${initialPill}`,
        );

        // Turn 1: substantial reply so compacting it shrinks request_body bytes.
        const turn1Prompt = "case:verbose first turn with substantial architecture notes";
        await sendAndWaitIdle(page, turn1Prompt);
        await poll(
          async () =>
            ((await page.locator("#context-usage").textContent())?.trim() ?? "") ===
            "1k / 4.1k (24%)",
          { timeout: 15_000, message: "usage pill updates to measured 1k / 4.1k (24%)" },
        );
        eq(
          await page.locator("#context-usage.usage-pill.warn").count(),
          0,
          "usage pill not in warn state at 24%",
        );
        const pillTitle = (await page.locator("#context-usage").getAttribute("title")) ?? "";
        assert(
          pillTitle.includes("1,012 / 4,096 tokens") &&
            pillTitle.includes("Prompt: 1,000") &&
            pillTitle.includes("Cached: 800 (80%)"),
          `usage pill tooltip carries exact numbers + cache hit rate: ${pillTitle}`,
        );

        // Turn 2: kept verbatim in the post-compaction tail (cutoff_index = 3).
        const turn2Prompt = "case:text keep this recent turn verbatim";
        await sendAndWaitIdle(page, turn2Prompt);
        const turn2Req = services.requests.findLast(
          (r) =>
            r.url === "/v1/chat/completions" &&
            !r.body.includes(UTILITY_DELTA) &&
            r.body.includes(turn2Prompt),
        );
        assert(turn2Req, "recorded turn 2 chat request");

        // Manual `/compact <focus>` carrying a hostile `<script>` payload.
        const focusNote = "preserve <script>alert('focus xss')</script> migration notes";
        const reqsBeforeCompact = services.requests.length;
        await page.fill("#input", `/compact ${focusNote}`);
        await page.press("#input", "Enter");
        await poll(
          async () => {
            const dividers = await page.locator("details.turn.compaction").count();
            const idle = await page.locator("#send").evaluate((el) => !el.disabled);
            return dividers === 1 && idle;
          },
          { timeout: 30_000, message: "manual /compact installed divider and re-enabled send" },
        );

        // Divider metadata, inert rendering, and CoT isolation.
        const divider = page.locator("details.turn.compaction").first();
        eq(await divider.getAttribute("data-trigger"), "manual", "divider trigger");
        eq(await divider.getAttribute("data-cutoff-index"), "3", "divider cutoff_index");
        eq(
          await divider.locator("script").count(),
          0,
          "no <script> nodes injected inside compaction divider",
        );
        const label = (await divider.locator("summary.compaction-label").textContent())?.trim() ?? "";
        assert(
          /^Context compacted \(manual\) · .+ → .+ tokens/.test(label),
          `compaction summary label format: ${label}`,
        );
        await divider.locator("summary.compaction-label").click();
        await poll(async () => await divider.evaluate((el) => el.open), {
          timeout: 5000,
          message: "compaction details opens on summary click",
        });
        const focusText = (await divider.locator(".compaction-focus").textContent())?.trim() ?? "";
        eq(focusText, `Focus: ${focusNote}`, "focus rendered verbatim as inert text");
        const summaryText = (await divider.locator(".compaction-summary").textContent()) ?? "";
        assert(
          summaryText.includes("## Goal & Constraints") &&
            summaryText.includes(`Focus preserved: ${focusNote}`) &&
            summaryText.includes("<script>alert('compaction xss')</script>"),
          `compaction summary contains structured body + inert payload: ${summaryText}`,
        );
        assert(
          !summaryText.includes("compaction-secret-cot"),
          `reasoning_content did not leak into summary: ${summaryText}`,
        );

        // Inline chronological order: turn 1 sits BEFORE divider; turn 2 sits AFTER.
        const liveOrder = await turnOrder(page);
        eq(
          liveOrder.map((x) => x.kind).join(","),
          "user,assistant,compaction,user,assistant",
          `live divider placed between turn 1 and turn 2: ${JSON.stringify(liveOrder)}`,
        );

        // Usage pill updates to post-compaction estimated tokens (`~...`).
        const postCompactPill = (await page.locator("#context-usage").textContent())?.trim() ?? "";
        assert(
          postCompactPill.startsWith("~") && postCompactPill.includes("/ 4.1k"),
          `post-compaction usage pill is estimated: ${postCompactPill}`,
        );

        // Cache-compatible request-prefix preservation on the summarization
        // call: [system, turn1_user, turn1_assistant] bytes match turn 2's
        // prefix verbatim, and the envelope delta is ONLY
        // `max_completion_tokens: 1024`.
        const compactReq = services.requests
          .slice(reqsBeforeCompact)
          .find(
            (r) =>
              r.url === "/v1/chat/completions" &&
              r.body.includes("Compact the conversation above into "),
          );
        assert(compactReq, "recorded compaction summarization request");
        const compactMsgs = JSON.parse(compactReq.body).messages;
        const turn2Msgs = JSON.parse(turn2Req.body).messages;
        eq(
          compactMsgs.map((m) => m.role).join(","),
          "system,user,assistant,user",
          "compaction request carries [system, turn1_user, turn1_assistant, instruction]",
        );
        eq(
          JSON.stringify(compactMsgs.slice(0, 3)),
          JSON.stringify(turn2Msgs.slice(0, 3)),
          "compaction request includes all three cutoff messages from turn 2",
        );
        assert(
          String(compactMsgs[3].content).startsWith("Compact the conversation above into "),
          "final compaction message is the summarization instruction",
        );
        const compactInstrMarker = ',{"role":"user","content":"Compact the conversation above into ';
        const cutIdx = compactReq.body.lastIndexOf(compactInstrMarker);
        assert(cutIdx > 0, "compaction instruction marker present in request body");
        assert(
          turn2Req.body.startsWith(compactReq.body.slice(0, cutIdx) + ","),
          "compaction summarization request preserves exact byte-prefix of turn 2",
        );
        const expectedCompactEnv = bodyParts(turn2Req.body).envelope.replace(
          ',"stream":true,"stream_options":{"include_usage":true}',
          ',"stream":true,"stream_options":{"include_usage":true},"max_completion_tokens":1024',
        );
        eq(
          bodyParts(compactReq.body).envelope,
          expectedCompactEnv,
          "compaction envelope differs only by max_completion_tokens=1024",
        );

        // Turn 3 after compaction: active window projects [system, checkpoint user,
        // checkpoint ack assistant, turn 2 user, turn 2 assistant, turn 3 user].
        const turn3Prompt = "case:text after manual compaction";
        const reqsBeforeTurn3 = services.requests.length;
        await sendAndWaitIdle(page, turn3Prompt);
        const turn3Req = services.requests
          .slice(reqsBeforeTurn3)
          .find(
            (r) =>
              r.url === "/v1/chat/completions" &&
              !r.body.includes(UTILITY_DELTA) &&
              r.body.includes(turn3Prompt),
          );
        assert(turn3Req, "recorded turn 3 chat request");
        const turn3Msgs = JSON.parse(turn3Req.body).messages;
        eq(
          turn3Msgs.map((m) => m.role).join(","),
          "system,user,assistant,user,assistant,user",
          "post-compaction active window maintains strict role alternation",
        );
        assert(
          String(turn3Msgs[1].content).startsWith("[Earlier conversation compacted]"),
          "compaction summary projected as synthetic user message",
        );
        assert(
          !turn3Req.body.includes(turn1Prompt),
          "compacted turn 1 excluded from active request window",
        );
        assert(
          String(turn3Msgs[3].content).includes(turn2Prompt),
          "kept tail turn 2 preserved verbatim in active request window",
        );

        // GET /threads/<id>/state parity (append-only scrollback + checkpoint).
        const stateRes = await page.request.get(`${base}/threads/${compactThread.id}/state`, {
          headers,
        });
        eq(stateRes.status(), 200, "thread state endpoint 200");
        const state = await stateRes.json();
        eq(state.live_turn, null, "settled state live_turn");
        eq(state.context_window, 4096, "state context_window");
        eq(state.compacting, false, "state compacting false after completion");
        eq(state.usage.tokens, 1012, "state usage tokens after turn 3");
        eq(state.usage.source, "measured", "state usage source after turn 3");
        eq(state.compactions.length, 1, "one persisted compaction checkpoint");
        eq(state.compactions[0].trigger_kind, "manual", "persisted trigger_kind");
        eq(state.compactions[0].cutoff_index, 3, "persisted cutoff_index");
        eq(state.compactions[0].focus, focusNote, "persisted focus");
        eq(state.compactions[0].before_tokens, 1012, "persisted before_tokens");
        assert(
          state.compactions[0].after_tokens > 0 &&
            state.compactions[0].after_tokens < state.compactions[0].before_tokens,
          `persisted after_tokens shrank: ${JSON.stringify(state.compactions[0])}`,
        );
        eq(state.messages.length, 7, "append-only thread_message scrollback preserved");

        // Page-reload fidelity: divider, summary, focus, scrollback, and usage pill
        // replay identically from persisted state.
        await page.reload();
        await connected(page);
        await poll(async () => (await selectedId(page)) === compactThread.id, {
          timeout: 15_000,
          message: "compaction thread re-selected after reload",
        });
        await poll(
          async () =>
            (await page.locator(".turn.user").count()) === 3 &&
            (await page.locator(".turn.assistant").count()) === 3 &&
            (await page.locator("details.turn.compaction").count()) === 1,
          { timeout: 15_000, message: "full scrollback + compaction divider replayed on reload" },
        );
        const reloadOrder = await turnOrder(page);
        eq(
          reloadOrder.map((x) => x.kind).join(","),
          "user,assistant,compaction,user,assistant,user,assistant",
          `reloaded divider position matches cutoff_index: ${JSON.stringify(reloadOrder)}`,
        );
        const replayedDivider = page.locator("details.turn.compaction").first();
        eq(await replayedDivider.getAttribute("data-trigger"), "manual", "replayed trigger");
        eq(await replayedDivider.getAttribute("data-cutoff-index"), "3", "replayed cutoff_index");
        eq(await replayedDivider.locator("script").count(), 0, "replayed divider stays inert");
        await replayedDivider.locator("summary.compaction-label").click();
        eq(
          (await replayedDivider.locator(".compaction-focus").textContent())?.trim(),
          `Focus: ${focusNote}`,
          "replayed focus matches",
        );
        assert(
          ((await replayedDivider.locator(".compaction-summary").textContent()) ?? "").includes(
            "<script>alert('compaction xss')</script>",
          ),
          "replayed summary matches",
        );
        eq(
          (await page.locator("#context-usage").textContent())?.trim(),
          "1k / 4.1k (24%)",
          "reloaded usage pill matches GET /threads/<id>/state",
        );
      } finally {
        const gone = await page.request
          .delete(`${base}/threads/${compactThread.id}`, { headers })
          .catch(() => null);
        const botGone = await page.request
          .delete(`${base}/bots/${made.botId}`, { headers })
          .catch(() => null);
        if (gone?.status() !== 204 || botGone?.status() !== 204) {
          console.warn(
            `context-compact cleanup incomplete: thread=${gone?.status() ?? "err"} bot=${botGone?.status() ?? "err"}`,
          );
        }
      }
    });

    // -- 18e. post-turn auto-compaction & reactive overflow recovery --------
    await test("context: post-turn auto-compaction and reactive overflow recovery", async () => {
      const headers = {
        authorization: `Bearer ${TOKEN}`,
        "content-type": "application/json",
      };
      const botId = await createBot("smart", "autocompact-bot", base, {
        context_window: 4096,
      });
      const createdThreads = [];
      const mkThread = async () => {
        const res = await page.request.post(`${base}/threads`, {
          data: { bot: botId },
          headers,
        });
        eq(res.status(), 201, "auto-compaction test thread created");
        const t = await res.json();
        createdThreads.push(t.id);
        return t;
      };
      try {
        // Part A: post-turn auto-compaction + `.usage-pill.warn`.
        const autoThread = await mkThread();
        await page.goto(`${base}/threads/${autoThread.id}`);
        await connected(page);
        await poll(async () => (await selectedId(page)) === autoThread.id, {
          timeout: 15_000,
          message: "auto-compaction thread selected",
        });

        await sendAndWaitIdle(page, "case:verbose baseline before high usage");

        // Turn 2 reports 3,500 / 4,096 tokens (85%): `.usage-pill.warn` lights
        // up immediately on commit, then the 1.5s debounce triggers background
        // auto-compaction automatically.
        await page.fill("#input", "case:highusage push context over threshold");
        await page.press("#input", "Enter");
        await poll(
          async () => {
            const pill = page.locator("#context-usage.usage-pill.warn");
            if ((await pill.count()) !== 1) return false;
            return ((await pill.textContent())?.trim() ?? "") === "3.5k / 4.1k (85%)";
          },
          { timeout: 15_000, interval: 50, message: "usage pill warns with 3.5k / 4.1k (85%)" },
        );

        await poll(
          async () =>
            (await page.locator('details.turn.compaction[data-trigger="auto"]').count()) === 1,
          { timeout: 30_000, message: "post-turn auto-compaction divider installed" },
        );
        await poll(
          async () => (await page.locator("#context-usage.usage-pill.warn").count()) === 0,
          { timeout: 10_000, message: "usage pill warning clears after auto-compaction" },
        );
        const autoState = await (
          await page.request.get(`${base}/threads/${autoThread.id}/state`, { headers })
        ).json();
        eq(autoState.compactions.length, 1, "one persisted auto checkpoint");
        eq(autoState.compactions[0].trigger_kind, "auto", "auto checkpoint trigger_kind");
        eq(autoState.compactions[0].cutoff_index, 3, "auto checkpoint cutoff_index");
        eq(autoState.compactions[0].before_tokens, 3500, "auto checkpoint before_tokens");
        assert(
          autoState.usage.tokens < 3500,
          `auto-compaction reduced active tokens: ${autoState.usage.tokens}`,
        );

        await page.reload();
        await connected(page);
        await poll(
          async () =>
            (await page.locator('details.turn.compaction[data-trigger="auto"]').count()) === 1,
          { timeout: 15_000, message: "auto-compaction divider replayed on reload" },
        );

        // Part B: reactive HTTP 400 overflow recovery.
        const overflowThread = await mkThread();
        await page.goto(`${base}/threads/${overflowThread.id}`);
        await connected(page);
        await poll(async () => (await selectedId(page)) === overflowThread.id, {
          timeout: 15_000,
          message: "overflow thread selected",
        });

        await sendAndWaitIdle(page, "case:verbose earlier context before overflow");
        await sendAndWaitIdle(page, "case:overflow trigger automatic overflow recovery");

        eq(
          await page.locator(".note.err").count(),
          0,
          "recovered overflow surfaces no error note",
        );
        const overflowReplies = await page.locator(".turn.assistant").allTextContents();
        eq(overflowReplies.length, 2, "two assistant bubbles after overflow recovery");
        assert(
          overflowReplies.some((t) => t.includes("Recovered after context overflow")),
          `overflow retry reply rendered: ${overflowReplies}`,
        );
        eq(
          await page.locator('details.turn.compaction[data-trigger="overflow"]').count(),
          1,
          "overflow compaction divider rendered",
        );
        const overflowOrder = await turnOrder(page);
        eq(
          overflowOrder.map((x) => x.kind).join(","),
          "user,assistant,compaction,user,assistant",
          `overflow divider placed between turn 1 and recovered turn 2: ${JSON.stringify(overflowOrder)}`,
        );
        const overflowState = await (
          await page.request.get(`${base}/threads/${overflowThread.id}/state`, { headers })
        ).json();
        eq(overflowState.compactions.length, 1, "one persisted overflow checkpoint");
        eq(overflowState.compactions[0].trigger_kind, "overflow", "overflow trigger_kind");
        eq(overflowState.compactions[0].cutoff_index, 3, "overflow cutoff keeps triggering user msg");
        eq(
          overflowState.messages.length,
          5,
          "overflow retry did not duplicate the user message",
        );

        await page.reload();
        await connected(page);
        await poll(
          async () =>
            (await page.locator('details.turn.compaction[data-trigger="overflow"]').count()) ===
              1 && (await page.locator(".turn.assistant").count()) === 2,
          { timeout: 15_000, message: "overflow divider + recovered turn replayed on reload" },
        );
      } finally {
        for (const id of createdThreads) {
          await page.request.delete(`${base}/threads/${id}`, { headers }).catch(() => null);
        }
        await page.request.delete(`${base}/bots/${botId}`, { headers }).catch(() => null);
      }
    });

    // -- 18f. MCP Streamable HTTP end-to-end (GitHub #258) ------------------
    // Configure an HTTP MCP server through Settings → MCP (with encrypted
    // auth + custom headers), verify masked headers and header clearing,
    // attach it to a bot, run live JSON and SSE tool calls, verify inert
    // hostile-text rendering, and verify DELETE session teardown on disable.
    await test("mcp-http: Settings UI, masked headers, JSON + SSE tool calls, DELETE teardown", async () => {
      const headers = {
        authorization: `Bearer ${TOKEN}`,
        "content-type": "application/json",
      };
      const mcpUrl = `http://127.0.0.1:${services.mcpHttpPort}/mcp`;
      const secretToken = services.mcpHttpSecretToken;
      const mcpSessionId = services.mcpHttpSessionId;
      const customTrace = "trace-42";
      const row = page.locator('.provider-row[data-mcp-name="remote_http"]');
      let made = null;
      try {
        await page.goto(`${base}/`);
        await connected(page);
        await openSettings(page);
        await settingsTab(page, "mcp");

        // Add HTTP MCP server via Settings → MCP full-screen editor.
        await page.click("#add-mcp-btn");
        await poll(async () => (await page.locator("#add-mcp-editor").count()) === 1, {
          timeout: 10_000,
          message: "add MCP editor opened",
        });
        await page.selectOption("#add-mcp-transport", "http");
        await poll(
          async () =>
            (await page.locator("#add-mcp-url").count()) === 1 &&
            (await page.locator("#add-mcp-headers").count()) === 1 &&
            (await page.locator("#add-mcp-command").count()) === 0,
          { timeout: 10_000, message: "HTTP transport fields rendered" },
        );
        await page.fill("#add-mcp-name", "remote_http");
        await page.fill("#add-mcp-url", mcpUrl);
        await page.fill(
          "#add-mcp-headers",
          `Authorization: Bearer ${secretToken}\nX-Custom-Trace: ${customTrace}`,
        );
        await page.click('#add-mcp-form button[type="submit"]');

        // Wait for the server card to appear enabled with discovered tools,
        // transport badge, URL, and masked header names.
        await poll(
          async () => {
            if ((await row.count()) !== 1) return false;
            const txt = (await row.textContent()) ?? "";
            return (
              txt.includes("remote_http__echo_json") &&
              txt.includes("remote_http__echo_sse")
            );
          },
          { timeout: 20_000, message: "HTTP MCP server registered and probed" },
        );
        const rowText = (await row.textContent()) ?? "";
        eq(
          await row.locator(".provider-head .badge", { hasText: /^http$/ }).count(),
          1,
          `HTTP transport badge rendered: ${rowText}`,
        );
        eq(
          await row.locator(".provider-head .badge", { hasText: /^enabled$/ }).count(),
          1,
          `enabled badge rendered: ${rowText}`,
        );
        assert(rowText.includes(mcpUrl), `endpoint URL rendered: ${rowText}`);
        assert(
          rowText.includes("Headers: Authorization, X-Custom-Trace"),
          `masked header names rendered: ${rowText}`,
        );
        assert(
          !rowText.includes(secretToken) && !rowText.includes(customTrace),
          "plaintext HTTP header values never leak into MCP card",
        );

        // Verify initialize + notifications/initialized + tools/list carried
        // both custom headers and Mcp-Session-Id.
        const initReq = services.mcpHttpRequests.find(
          (r) => r.rpcMethod === "initialize",
        );
        assert(initReq, "mock HTTP MCP received initialize");
        eq(
          initReq.headers["authorization"],
          `Bearer ${secretToken}`,
          "initialize carried Authorization header",
        );
        eq(
          initReq.headers["x-custom-trace"],
          customTrace,
          "initialize carried X-Custom-Trace header",
        );
        eq(
          initReq.headers["mcp-protocol-version"],
          "2025-06-18",
          "initialize carried MCP-Protocol-Version header",
        );
        const initializedReq = services.mcpHttpRequests.find(
          (r) => r.rpcMethod === "notifications/initialized",
        );
        assert(initializedReq, "mock HTTP MCP received notifications/initialized");
        eq(
          initializedReq.headers["mcp-session-id"],
          mcpSessionId,
          "notifications/initialized carried Mcp-Session-Id",
        );

        // Edit HTTP server: verify headers stay masked, clear X-Custom-Trace,
        // keep Authorization intact.
        await row.locator('button[aria-label="Edit MCP server remote_http"]').click();
        await poll(
          async () => (await page.locator("#edit-mcp-remote_http-editor").count()) === 1,
          { timeout: 10_000, message: "HTTP MCP edit editor opened" },
        );
        const editDialogText =
          (await page.locator("#edit-mcp-remote_http-editor").textContent()) ?? "";
        assert(
          !editDialogText.includes(secretToken) && !editDialogText.includes(customTrace),
          "plaintext HTTP header values never leak into Edit editor",
        );
        eq(
          await page.locator("#edit-mcp-remote_http-headers").inputValue(),
          "",
          "Edit headers textarea starts blank",
        );
        await page.check('input[name="clear_header:X-Custom-Trace"]');
        await page.click('#edit-mcp-remote_http-form button[type="submit"]');
        await poll(
          async () => {
            if ((await page.locator("#edit-mcp-remote_http-editor").count()) !== 0) {
              return false;
            }
            const txt = (await row.textContent()) ?? "";
            return (
              txt.includes("Headers: Authorization") &&
              !txt.includes("X-Custom-Trace")
            );
          },
          { timeout: 20_000, message: "cleared X-Custom-Trace header and kept Authorization" },
        );

        // Attach remote_http to a bot and run live JSON + SSE tool calls.
        made = await createBotThread("smart", "mcp-http-bot", {
          mcp_servers: ["remote_http"],
        });
        await page.goto(`${base}/threads/${made.thread.id}`);
        await connected(page);
        await poll(async () => (await selectedId(page)) === made.thread.id, {
          timeout: 15_000,
          message: "MCP HTTP thread selected",
        });

        const reqIdxBeforeCalls = services.mcpHttpRequests.length;
        await sendAndWaitIdle(page, "case:mcp_json exercise application/json MCP tool");
        const jsonReply = (await page.locator(".turn.assistant").last().textContent()) ?? "";
        assert(
          jsonReply.includes("MCP JSON tool complete: hello-json."),
          `JSON MCP tool reply: ${jsonReply}`,
        );
        // Open the JSON tool popup to assert completed status, decoded JSON
        // result content, literal hostile markup, and zero injected scripts
        // across the component shadow root (where the popup mounts).
        const jsonChip = page.locator('.turn.tool[data-tool="remote_http__echo_json"]');
        eq(await jsonChip.count(), 1, "JSON MCP tool chip rendered");
        await jsonChip.first().click();
        const jsonPop = page.locator("dialog[open] article.tool-pop");
        await jsonPop.waitFor({ timeout: 10_000 });
        const jsonInfo = await jsonPop.evaluate((el) => ({
          status: el.querySelector(".tool-status")?.textContent?.trim() ?? "",
          pres: [...el.querySelectorAll("pre")].map((p) => p.textContent ?? ""),
        }));
        eq(jsonInfo.status, "completed", "JSON MCP tool completed");
        const jsonResult = jsonInfo.pres[jsonInfo.pres.length - 1] ?? "";
        assert(
          jsonResult.includes('"mode":"json"') &&
            jsonResult.includes('"message":"hello-json"') &&
            jsonResult.includes("<script>alert('mcp-http')</script>"),
          `JSON MCP tool result popup: ${jsonResult}`,
        );
        const mcpScripts = await page.evaluate(() => ({
          shadow:
            document
              .querySelector("lustre-server-component")
              ?.shadowRoot?.querySelectorAll("script").length ?? -1,
        }));
        eq(mcpScripts.shadow, 0, "no <script> elements injected in shadow root");
        await page.mouse.click(10, 10);
        await poll(
          () => page.locator("dialog[open]").count().then((c) => c === 0),
          { timeout: 10_000, message: "JSON MCP tool popup dismissed" },
        );

        await sendAndWaitIdle(page, "case:mcp_sse exercise text/event-stream MCP tool");
        const sseReply = (await page.locator(".turn.assistant").last().textContent()) ?? "";
        assert(
          sseReply.includes("MCP SSE tool complete: hello-sse."),
          `SSE MCP tool reply: ${sseReply}`,
        );
        const sseChip = page.locator('.turn.tool[data-tool="remote_http__echo_sse"]');
        eq(await sseChip.count(), 1, "SSE MCP tool chip rendered");
        await sseChip.first().click();
        const ssePop = page.locator("dialog[open] article.tool-pop");
        await ssePop.waitFor({ timeout: 10_000 });
        const sseInfo = await ssePop.evaluate((el) => ({
          status: el.querySelector(".tool-status")?.textContent?.trim() ?? "",
          pres: [...el.querySelectorAll("pre")].map((p) => p.textContent ?? ""),
        }));
        eq(sseInfo.status, "completed", "SSE MCP tool completed");
        const sseResult = sseInfo.pres[sseInfo.pres.length - 1] ?? "";
        assert(
          sseResult.includes('"mode":"sse"') &&
            sseResult.includes('"message":"hello-sse"'),
          `SSE MCP tool result popup: ${sseResult}`,
        );
        await page.mouse.click(10, 10);
        await poll(
          () => page.locator("dialog[open]").count().then((c) => c === 0),
          { timeout: 10_000, message: "SSE MCP tool popup dismissed" },
        );

        // Verify both tools/call requests carried Authorization + Mcp-Session-Id
        // and did NOT carry the cleared X-Custom-Trace header.
        const postEditCalls = services.mcpHttpRequests
          .slice(reqIdxBeforeCalls)
          .filter((r) => r.rpcMethod === "tools/call");
        eq(postEditCalls.length, 2, "two live tools/call requests recorded");
        for (const callReq of postEditCalls) {
          eq(
            callReq.headers["authorization"],
            `Bearer ${secretToken}`,
            "tools/call carried kept Authorization header",
          );
          eq(
            callReq.headers["mcp-session-id"],
            mcpSessionId,
            "tools/call carried Mcp-Session-Id",
          );
          eq(
            callReq.headers["x-custom-trace"],
            undefined,
            "cleared X-Custom-Trace header omitted after edit",
          );
        }

        // Disable the HTTP MCP server in Settings → MCP and verify DELETE
        // session teardown reaches the mock server.
        const reqIdxBeforeDisable = services.mcpHttpRequests.length;
        await openSettings(page);
        await settingsTab(page, "mcp");
        await row.locator('button[aria-label="Disable MCP server remote_http"]').click();
        await poll(
          async () =>
            services.mcpHttpRequests
              .slice(reqIdxBeforeDisable)
              .some(
                (r) =>
                  r.method === "DELETE" &&
                  r.headers["mcp-session-id"] === mcpSessionId &&
                  r.headers["authorization"] === `Bearer ${secretToken}`,
              ),
          { timeout: 15_000, message: "DELETE session teardown received on disable" },
        );
      } finally {
        if (made?.thread?.id) {
          await page.request
            .delete(`${base}/threads/${made.thread.id}`, { headers })
            .catch(() => null);
        }
        if (made?.botId) {
          await page.request
            .delete(`${base}/bots/${made.botId}`, { headers })
            .catch(() => null);
        }
        // Best-effort UI cleanup of the MCP server so no residual row remains.
        await row
          .locator('button[aria-label="Delete MCP server remote_http"]')
          .click()
          .catch(() => null);
        await row
          .locator(".confirm-strip button.danger-btn")
          .click()
          .catch(() => null);
      }
    });

    // -- 19. no uncaught page errors ----------------------------------------
    // Guards the shell scripts (and the runtime wiring) as a whole: any
    // uncaught exception on any page the suite opened fails the run — a
    // dead script otherwise sails through with green per-behavior tests.
    await test("page: no uncaught browser errors", async () => {
      eq(pageErrors.length, 0, `pageerrors: ${pageErrors.join(" | ")}`);
    });
  } catch (err) {
    console.error("fatal:", err);
    exitCode = 1;
  } finally {
    writeFileSync(
      new URL("./report.json", import.meta.url),
      JSON.stringify({ results, summary: summarize() }, null, 2),
    );
    if (browser) await browser.close().catch(() => {});
    if (page) await page.close().catch(() => {});
    await pair.stop();
    await main.stop();
    await guard.stop();
    await services.close();
    const summary = summarize();
    console.log(`\n${summary.passed} passed, ${summary.failed} failed`);
    if (summary.failed > 0) {
      console.log("nexus log tail:\n" + main.log().split("\n").slice(-30).join("\n"));
      exitCode = 1;
    }
    process.exit(exitCode);
  }

  function summarize() {
    const passed = results.filter((r) => r.status === "pass").length;
    const failed = results.length - passed;
    return { passed, failed };
  }
}

main();
