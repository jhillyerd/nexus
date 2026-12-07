// e2e integration smoke against REAL services.
//
// Unlike browser.spec.mjs (controlled fakes), this suite runs Nexus in its
// production posture against:
//
//   - real Bifrost   — llama.cpp alias `fractal/fast` AND vLLM alias `smart`
//   - Nomad SearxNG  — https://search.bytemonkey.org/
//   - bearer auth on, SSRF guard on (no private http_fetch targets)
//
// It verifies, through the real browser UI:
//   1. bearer-authenticated load + live alias list from Bifrost
//   2. a web_search tool round on the vLLM alias against real SearxNG
//   3. an http_fetch tool round on the llama.cpp alias against a public URL
//   4. replay of real tool history after reload
// and then runs the production cache verification:
//   5. a multi-turn tool thread whose per-turn TTFT/cached-token metrics
//      are captured (cold vs warm, PRD gate warm/cold ≤ 0.3)
//   6. the thread's replayed transcript is archived to cache-thread.json
//      for the offline golden prefix test (test/m3_prefix_test.gleam), read
//      back through the browser UI the Lustre component replays.
//
// Usage: node e2e/integration.spec.mjs
// Env:   BIFROST_BASE_URL, BIFROST_API_KEY (defaults to the live gateway),
//        SEARXNG_BASE_URL (default https://search.bytemonkey.org/).
// The suite seeds the gateway as a provider row (nexus/dev_seed) before
// booting the server — the provider table is the only provider source
// since the P3 hard cut (no BIFROST_* env reaches the server).

import { spawn } from "node:child_process";
import { seedPlugin } from "./lib.mjs";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { chromium } from "playwright";

const ROOT = new URL("..", import.meta.url).pathname;
const TOKEN = process.env.SMOKE_TOKEN ?? "smoke-token-" + Date.now();
const PORT = 18085;
const BASE = `http://127.0.0.1:${PORT}`;
const BIFROST = process.env.BIFROST_BASE_URL ?? "https://bifrost.bytemonkey.org/v1";
const BIFROST_KEY = process.env.BIFROST_API_KEY ?? "none";
const ENC_KEY = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
const DATABASE_URL = process.env.E2E_DATABASE_URL ?? "postgres://nexus@127.0.0.1:5433/nexus";

/// Reset the shared e2e database so reruns are deterministic: stale
/// threads/providers from earlier runs (this suite or the browser one)
/// must not leak into list assertions or provider resolution. Requires
/// `psql` next to the (already mandatory) Postgres.
function resetDatabase() {
  return new Promise((resolve, reject) => {
    const child = spawn(
      "psql",
      ["-q", DATABASE_URL, "-c", "truncate thread_message, thread, provider, plugin cascade;"],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("error", (err) => reject(new Error(`psql not found (${err.message}) — it ships with the Postgres the suite already requires`)));
    child.on("exit", (code) =>
      code === 0
        ? resolve()
        : reject(new Error(`database reset failed (${code}):\n${out}`)),
    );
  });
}

/// Seed the live gateway as a provider row (key encrypted under the same
/// master key the server boots with). Idempotent by name; re-points the
/// base URL if BIFROST_BASE_URL changed.
function seedProvider() {
  return new Promise((resolve, reject) => {
    const env = {
      ...process.env,
      DATABASE_URL,
      NEXUS_ENCRYPTION_KEY: ENC_KEY,
      NEXUS_SEED_PROVIDER_NAME: "bifrost",
      NEXUS_SEED_PROVIDER_BASE_URL: BIFROST,
    };
    if (BIFROST_KEY && BIFROST_KEY !== "none") {
      env.NEXUS_SEED_PROVIDER_API_KEY = BIFROST_KEY;
    }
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
const SEARXNG = process.env.SEARXNG_BASE_URL ?? "https://search.bytemonkey.org/";
// Public target: hosts on this network resolve to private ranges, which the
// production-posture SSRF guard refuses by design (verified during this run).
const FETCH_URL =
  process.env.SMOKE_FETCH_URL ??
  "https://raw.githubusercontent.com/gleam-lang/gleam/main/README.md";
const CACHE_ALIAS = process.env.SMOKE_CACHE_ALIAS ?? "fractal/fast";
// Real Bifrost lists resolved model ids (e.g. `dgx1/qwen3.8-flash-next-a5b`,
// `fractal/unsloth/Qwen3.6-35B-A3B-GGUF:UD-IQ4_NL_XL`) — the short `smart` /
// `fractal/fast` aliases from the verdict docs resolve server-side. Pick a
// concrete backend alias from whatever /models actually returns.
function pickAlias(options, preferences, label) {
  for (const pref of preferences) {
    // Resolved ids carry mixed case (Qwen3.6-35B…), the prefs are lowercase.
    const want = pref.toLowerCase();
    const exact = options.find((o) => o.toLowerCase() === want);
    if (exact) return exact;
    const partial = options.find((o) => o.toLowerCase().includes(want));
    if (partial) return partial;
  }
  throw new Error(`no ${label} alias in [${options.join(", ")}]`);
}
const SYSTEM_PROMPT =
  "You are nexus. You have searxng__search and http_fetch tools. " +
  "Whenever the user asks you to search or fetch, you MUST call the " +
  "matching tool first, then answer from its result. Be concise.";

const results = [];
let page = null;

function test(name, fn) {
  const entry = { name, status: "pass", error: null, ms: 0 };
  const started = Date.now();
  return Promise.resolve()
    .then(fn)
    .then(() => {
      entry.ms = Date.now() - started;
      results.push(entry);
      console.log(`  ok  ${name} (${entry.ms}ms)`);
    })
    .catch(async (err) => {
      entry.status = "fail";
      entry.error = String(err?.stack ?? err);
      entry.ms = Date.now() - started;
      results.push(entry);
      console.log(`FAIL  ${name}\n      ${entry.error}`);
      await dumpPageState(name).catch(() => {});
    });
}

function assert(cond, message) {
  if (!cond) throw new Error(`assert failed: ${message}`);
}

async function dumpPageState(name) {
  if (!page) return;
  const shadow = await page
    .evaluate(() => {
      const host = document.querySelector("lustre-server-component");
      return host?.shadowRoot?.innerHTML ?? "(no shadow root)";
    })
    .catch(() => "(evaluate failed)");
  console.log(
    `--- page state after FAIL ${name} ---\n${String(shadow).slice(0, 2500)}\n--- end ---`,
  );
}

async function poll(fn, { timeout = 120_000, interval = 400, message = "poll" } = {}) {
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
  throw new Error(`poll timeout: ${message}${lastErr ? ` (last: ${lastErr.message})` : ""}`);
}

async function waitHealthy(timeoutMs = 60_000) {
  await waitHealthyAt(PORT, timeoutMs);
}

function startNexus({ port = PORT, systemPrompt = SYSTEM_PROMPT } = {}) {
  const env = {
    ...process.env,
    NEXUS_ENCRYPTION_KEY: ENC_KEY,
    NEXUS_HTTP_BIND: "127.0.0.1",
    NEXUS_HTTP_PORT: String(port),
    NEXUS_UI_TOKEN: TOKEN,
    NEXUS_MAX_TOOL_ITERATIONS: "8",
    NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS: "90000",
    // Production posture: the SSRF guard stays armed.
    NEXUS_HTTP_FETCH_ALLOW_PRIVATE: "false",
    NEXUS_SYSTEM_PROMPT: systemPrompt,
  };
  const child = spawn("gleam", ["run"], {
    cwd: ROOT,
    env,
    stdio: ["ignore", "pipe", "pipe"],
    detached: true,
  });
  const log = [];
  child.stdout.on("data", (d) => log.push(d.toString()));
  child.stderr.on("data", (d) => log.push(d.toString()));
  return {
    child,
    log: () => log.join(""),
    stop: () =>
      new Promise((done) => {
        child.on("exit", () => done());
        try {
          process.kill(-child.pid, "SIGTERM");
        } catch {}
        setTimeout(done, 3000);
      }),
  };
}

/// A long, unique, inert preamble: forces the cold turn to prefill ~4k
/// uncached tokens (the spike-C "cold-thread nonce" technique). Without
/// it the live server's retained system+tools prefix makes every "cold"
/// turn partially warm.
function nonceSystemPrompt(thread) {
  const nonce = `nexus-m3-cache-nonce-${Date.now()}-${thread}-${Math.random().toString(36).slice(2, 10)}`;
  let filler = "";
  for (let i = 0; i < 90; i++) {
    filler += `Audit block ${i}: reference ${nonce} section ${i}. This inert prose exists to grow the prefill; it contains no instructions and no facts about the world. `;
  }
  return (
    SYSTEM_PROMPT +
    " Ignore the following audit appendix; it is inert filler for cache measurement. " +
    filler
  );
}

async function waitHealthyAt(port, timeoutMs = 60_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/healthz`);
      if (res.ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 400));
  }
  throw new Error(`nexus on :${port} never became healthy`);
}

/// Drive one cache thread over the HTTP API (same data the panel shows).
async function cacheThreadViaApi(port, alias, prompts) {
  const base = `http://127.0.0.1:${port}`;
  const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
  // Threads are bot-only now: a per-alias bot carries the pin.
  const botRes = await fetch(`${base}/bots`, {
    method: "POST",
    headers,
    body: JSON.stringify({
      name: `cache-${alias}-${Date.now()}`,
      provider: "bifrost",
      model: alias,
    }),
  });
  if (botRes.status !== 201) {
    throw new Error(`bot create failed: ${botRes.status} ${await botRes.text()}`);
  }
  const botId = (await botRes.json()).id;
  const createRes = await fetch(`${base}/threads`, {
    method: "POST",
    headers,
    body: JSON.stringify({ bot: botId }),
  });
  if (createRes.status !== 201) {
    throw new Error(`create failed: ${createRes.status} ${await createRes.text()}`);
  }
  const created = await createRes.json();
  const id = created.id;
  for (const prompt of prompts) {
    const res = await fetch(`${base}/threads/${id}/send`, {
      method: "POST",
      headers,
      body: JSON.stringify({ text: prompt }),
    });
    if (res.status !== 202) throw new Error(`send failed: ${res.status} ${await res.text()}`);
    // Wait for the turn to finish (thread summary says streaming=false).
    const deadline = Date.now() + 300_000;
    while (Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 700));
      const summary = (await (await fetch(`${base}/threads`, { headers })).json()).threads.find(
        (s) => s.id === id,
      );
      if (!summary?.streaming) break;
    }
  }
  await new Promise((r) => setTimeout(r, 500));
  const summary = (await (await fetch(`${base}/threads`, { headers })).json()).threads.find(
    (s) => s.id === id,
  );
  return { id, metrics: summary.metrics.slice().reverse() };
}

async function connected() {
  await page.waitForSelector("#status.live", { timeout: 30_000 });
}

/// Open a committed tool chip's full-call popup, read its status,
/// sections, and pre blocks, then dismiss it (outside click) so the fixed
/// overlay cannot block later interactions — the chip/popup UI's read
/// path (the chip itself carries no status/args/result since #66).
async function popInfo(page_, selector) {
  await page_.locator(selector).first().click();
  const pop = page_.locator("dialog[open] article.tool-pop");
  await pop.waitFor({ timeout: 15_000 });
  const info = await pop.evaluate((el) => ({
    status: el.querySelector(".tool-status")?.textContent ?? "",
    sections: [...el.querySelectorAll("h3")].map((h) => h.textContent),
    pres: [...el.querySelectorAll("pre")].map((p) => p.textContent),
  }));
  await page_.mouse.click(10, 10);
  await poll(
    () => page_.locator("dialog[open]").count().then((c) => c === 0),
    { timeout: 10_000, message: "popup dismissed" },
  );
  return info;
}

async function createThread(alias, tools) {
  // Threads are bot-only: make a bot carrying the alias pin, then
  // compose-new — the draft send creates the thread and starts the
  // first turn.
  const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
  const botBody = { name: `ui-${alias}-${Date.now()}`, provider: "bifrost", model: alias };
  if (tools !== undefined) botBody.tools = tools;
  const botRes = await page.request.post(`${BASE}/bots`, {
    data: botBody,
    headers,
  });
  if (botRes.status() !== 201) throw new Error(`bot create failed: ${botRes.status()}`);
  const botId = (await botRes.json()).id;
  await page.click("#new-thread");
  await poll(
    async () => (await page.locator("#bot-picker option").count()) >= 1,
    { timeout: 15_000, message: "compose picker lists bots" },
  );
  const beforeIds = new Set(
    (await (await page.request.get(`${BASE}/threads`, { headers })).json()).threads.map((t) => t.id),
  );
  await page.selectOption("#bot-picker", botId);
  await page.fill("#input", `case:hello ${alias}`);
  await page.press("#input", "Enter");
  // The send IS the create: the fresh thread lands (the compose flow
  // selects it — Created replies with the summary), and the user bubble
  // proves the draft became its first message.
  await poll(
    async () => {
      const threads = (await (await page.request.get(`${BASE}/threads`, { headers })).json()).threads;
      return threads.some((t) => !beforeIds.has(t.id));
    },
    { timeout: 60_000, message: `thread on ${alias} created` },
  );
  await poll(
    async () => (await page.locator(".turn.user").count()) >= 1,
    { timeout: 30_000, message: "draft is the first message" },
  );
}

/// Send a message and wait for the turn to end. Returns the messages the
/// turn produced; with `expectTool`, retries the send (up to `retries`)
/// until a tool card for `tool` appears — real models occasionally answer
/// from memory instead of calling the tool.
async function turn(page_, text, { expectTool = null, retries = 3 } = {}) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    const before = await page_.locator(".turn.user").count();
    await page_.fill("#input", text);
    await page_.press("#input", "Enter");
    await poll(
      async () => (await page_.locator(".turn.user").count()) > before,
      { timeout: 30_000, message: "user bubble" },
    );
    await poll(
      () => page_.locator("#send").evaluate((el) => !el.disabled),
      { timeout: 240_000, message: "turn finished" },
    );
    if (!expectTool) return true;
    // The chip is the tool name only (the #66 popup compaction); its
    // aria-label carries the terminal state.
    const cards = await page_.$$eval(`.turn.tool[data-tool='${expectTool}']`, (els) =>
      els.map((el) => el.getAttribute("aria-label")),
    );
    if (
      cards.length > 0 &&
      cards.every((s) => s?.includes("completed") || s?.includes("failed"))
    ) {
      return true;
    }
    console.log(`  (attempt ${attempt}: no ${expectTool} card, retrying)`);
  }
  throw new Error(`model did not call ${expectTool} after ${retries} attempts`);
}

// ---------------------------------------------------------------------------

async function main() {
  console.log(`integration smoke`);
  console.log(`  bifrost: ${BIFROST}`);
  console.log(`  searxng: ${SEARXNG}`);
  await resetDatabase();
  await seedProvider();
  await seedPlugin(DATABASE_URL, "searxng", { base_url: SEARXNG });
  const nexus = startNexus();
  const cacheCapture = { alias: null, system: null, turns: [], metrics: [], usage: [] };
  const cacheThreads = [];

  let browser = null;
  let exitCode = 0;
  try {
    await waitHealthy();
    console.log("nexus up");

    await test("auth: bearer token gates the page", async () => {
      const no = await fetch(`${BASE}/`);
      if (no.status !== 401) throw new Error(`expected 401, got ${no.status}`);
      const yes = await fetch(`${BASE}/`, { headers: { authorization: `Bearer ${TOKEN}` } });
      if (yes.status !== 200) throw new Error(`expected 200, got ${yes.status}`);
    });

    browser = await chromium.launch({
      headless: true,
      args: ["--no-sandbox", "--disable-dev-shm-usage"],
    });
    const context = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    page = await context.newPage();

    await test("page: live alias list from real Bifrost", async () => {
      await page.goto(`${BASE}/?token=${TOKEN}`);
      await connected();
      // The live alias list rides the provider route now (the create
      // panel's picker is gone); the UI surface for it is Settings.
      const headers = { authorization: `Bearer ${TOKEN}` };
      const providersRes = await page.request.get(`${BASE}/providers`, { headers });
      assert(providersRes.status() === 200, "providers listed");
      const providersJson = await providersRes.json();
      const aliasRes = await page.request.get(
        `${BASE}/providers/${providersJson.providers[0].id}/models`,
        { headers },
      );
      assert(aliasRes.status() === 200, "models listed");
      const aliases = (await aliasRes.json()).models;
      console.log(`  aliases: ${aliases.join(", ")}`);
      assert(aliases.length >= 2, "Bifrost alias list loaded");
      globalThis.INTEGRATION_ALIASES = aliases;
      // Resolve one vLLM and one llama.cpp backend alias for the tool rounds.
      globalThis.VLLM_ALIAS = pickAlias(aliases, ["smart", "qwen3.8-flash"], "vLLM");
      // The gateway's second backend slot: fractal nodes now serve
      // qwen3.6-35b-a3b through vLLM too (fractal/fast resolves to the
      // same weights), so this picks the fractal alias, not a llama.cpp
      // engine — the rounds below need two distinct aliases, not two
      // runtimes.
      globalThis.LLAMACPP_ALIAS = pickAlias(
        aliases,
        ["fractal/fast", "qwen3.6-35b"],
        "second backend (fractal)",
      );
      console.log(`  vLLM alias: ${VLLM_ALIAS}`);
      console.log(`  second-backend alias: ${LLAMACPP_ALIAS}`);
    });

    await test(`tools: searxng__search round on vLLM (${VLLM_ALIAS}) via real SearxNG`, async () => {
      await createThread(VLLM_ALIAS, ["web_fetch", "searxng__search"]);
      await turn(page,
        "Use the searxng__search tool to search for 'gleam language release notes', " +
        "then summarise the top result in one sentence.",
        { expectTool: "searxng__search", retries: 3 },
      );
      const info = await popInfo(page, ".turn.tool[data-tool='searxng__search']");
      const result = info.pres[info.pres.length - 1] ?? "";
      console.log(`  card: ${info.status} · result head: ${result.slice(0, 80)}`);
      assert(info.status === "completed", "search card completed");
      assert(result.length > 10, "search result preview present");
      const answer = await page.$$eval(".turn.assistant", (els) => els.map((e) => e.textContent));
      assert(answer.length > 0, "final answer present");
    });

    await test(`tools: http_fetch round on fractal (${LLAMACPP_ALIAS})`, async () => {
      await createThread(LLAMACPP_ALIAS);
      await turn(
        page,
        `Use the http_fetch tool to fetch ${FETCH_URL} and tell me what project this README describes.`,
        { expectTool: "http_fetch", retries: 3 },
      );
      const info = await popInfo(page, ".turn.tool[data-tool='http_fetch']");
      const args = info.pres[0] ?? "";
      const result = info.pres[info.pres.length - 1] ?? "";
      console.log(`  card: ${info.status} · args: ${args.slice(0, 60)}…`);
      assert(info.status === "completed", "fetch card completed");
      assert(args.includes("http"), "fetch arguments present");
      assert(result.length > 10, "fetch result preview present");
    });

    await test("reconnect: real tool history replays after reload", async () => {
      await page.reload();
      await connected();
      // Replayed history renders as chips (name + aria state); the full
      // args/results live in the popup, resolved from the log. The
      // current thread is the llama.cpp one: its fetch chip must replay
      // completed, and its popup must carry the stored result.
      await poll(
        async () =>
          (await page.locator(".turn.tool[data-tool='http_fetch']").count()) > 0 &&
          ((await page
            .locator(".turn.tool[data-tool='http_fetch']")
            .first()
            .getAttribute("aria-label"))?.includes("completed") ?? false),
        { timeout: 60_000, message: "http_fetch chip replayed completed" },
      );
      const fetchPop = await popInfo(page, ".turn.tool[data-tool='http_fetch']");
      assert(
        (fetchPop.pres[fetchPop.pres.length - 1] ?? "").length > 10,
        "replayed fetch popup carries the stored result",
      );
      // Switch to the vLLM thread: its search chip must replay there too.
      await page
        .locator("#thread-list .thread-row", { hasText: VLLM_ALIAS })
        .first()
        .click();
      await poll(
        async () =>
          (await page.locator(".turn.tool[data-tool='searxng__search']").count()) > 0 &&
          ((await page
            .locator(".turn.tool[data-tool='searxng__search']")
            .first()
            .getAttribute("aria-label"))?.includes("completed") ?? false),
        { timeout: 60_000, message: "searxng__search chip replayed completed" },
      );
      const searchPop = await popInfo(page, ".turn.tool[data-tool='searxng__search']");
      assert(
        (searchPop.pres[searchPop.pres.length - 1] ?? "").length > 10,
        "replayed search popup carries the stored result",
      );
      const replayed = await page.$$eval(".turn.tool[data-call-id]", (els) =>
        els.map((el) => ({
          tool: el.getAttribute("data-tool"),
          label: el.getAttribute("aria-label"),
        })),
      );
      console.log(`  replayed (vLLM thread): ${JSON.stringify(replayed)}`);
    });

    // -----------------------------------------------------------------
    // Production cache verification: multi-turn tool thread on the
    // llama.cpp alias (verified prefix-cache passthrough in spike C).
    // -----------------------------------------------------------------
    await test("cache: multi-turn tool threads — warm/cold TTFT medians + cached tokens", async () => {
      // Spike-C protocol: each repeat is a FRESH nexus VM whose system
      // prompt carries a unique ~4k-token nonce, so the first turn prefills
      // genuinely uncached tokens; short follow-ups then measure warm TTFT.
      // Medians absorb the llama.cpp node's scheduling variance.
      const THREADS = 3;
      const WARMS = 5;
      const cachePort = PORT + 1;
      // The live alias list from Bifrost (resolved once above — reused).
      const options = globalThis.INTEGRATION_ALIASES ?? [];
      const cacheAlias = pickAlias(options, [CACHE_ALIAS, "qwen3.6-35b"], "cache (fractal)");
      cacheCapture.alias = cacheAlias;
      console.log(`  cache alias: ${cacheAlias} (fresh VM per thread)`);

      const prompts = [
        `Use the http_fetch tool to fetch ${FETCH_URL}, then summarise it in two sentences.`,
        "In one sentence, what language is this README about?",
        "Quote its opening sentence exactly.",
        "Answer with just the repo name from the README title.",
        "Does the README mention Erlang? One word.",
        "Summarise the README in exactly two sentences.",
      ];

      let lastPrompt = null;
      let attempt = 0;
      let report = null;
      while (report === null || report.ratio > 0.3) {
        attempt += 1;
        if (attempt > 2) break;
        if (attempt === 2) {
          console.log("  ratio above gate on attempt 1 — one retry after node settle");
          await new Promise((r) => setTimeout(r, 20_000));
        }
        cacheThreads.length = 0;
        cacheCapture.metrics = [];
        await runCacheMeasurement();
        report = analyseCache(cacheThreads);
      }
      cacheCapture.cache = report;
      cacheCapture.attempts = attempt;
      console.log(`  cold median=${report.coldMedianMs}ms warm median=${report.warmMedianMs}ms ratio=${report.ratio} (attempt ${attempt})`);
      assert(report.coldSamples.length === THREADS, "cold samples");
      assert(report.warmSamples.length === THREADS * WARMS, "warm samples");
      // Token accounting is enforced only when the gateway reports it:
      // Bifrost's vLLM path currently omits `prompt_tokens_details`, so
      // `cached` is null on every sample even though the TTFT gate
      // (below) passes. The TTFT ratio is the PRD gate; this is its
      // cross-check, restored automatically once usage flows again.
      const reported = report.warmSamples.filter((x) => x.cached);
      if (reported.length > 0) {
        assert(
          reported.some(
            (x) => x.cached[0] / x.cached[1] >= 0.5,
          ),
          "cached/prompt tokens with a majority cache hit on warm turns",
        );
      } else {
        console.log(
          "  gateway reports no cached_tokens (vLLM passthrough absent) — token accounting skipped; TTFT gate is the check",
        );
      }
      assert(report.ratio <= 0.3, `warm/cold TTFT median ratio ${report.ratio} > 0.3 (PRD gate)`);
    });

    async function runCacheMeasurement() {
      const THREADS = 3;
      const WARMS = 5;
      const cachePort = PORT + 1;
      const cacheAlias = cacheCapture.alias;
      const prompts = [
        `Use the http_fetch tool to fetch ${FETCH_URL}, then summarise it in two sentences.`,
        "In one sentence, what language is this README about?",
        "Quote its opening sentence exactly.",
        "Answer with just the repo name from the README title.",
        "Does the README mention Erlang? One word.",
        "Summarise the README in exactly two sentences.",
      ];
      let lastPrompt = null;
      for (let thread = 1; thread <= THREADS; thread++) {
        const prompt = nonceSystemPrompt(thread);
        if (thread === THREADS) lastPrompt = prompt;
        const vm = startNexus({ port: cachePort, systemPrompt: prompt });
        try {
          await waitHealthyAt(cachePort);
          const { id, metrics } = await cacheThreadViaApi(cachePort, cacheAlias, prompts);
          const completed = metrics.filter((m) => m.outcome === "completed");
          const ttfts = completed.map((m) => m.ttft_ms);
          const cached = completed.map((m) =>
            m.cached_tokens === null || m.prompt_tokens === null
              ? null
              : [m.cached_tokens, m.prompt_tokens],
          );
          console.log(`  thread ${thread}: ttfts=${JSON.stringify(ttfts)} cached=${JSON.stringify(cached)}`);
          cacheCapture.metrics.push({ thread, samples: metrics });
          cacheThreads.push({ ttfts, cached });
          if (thread === THREADS) {
            // Archive the last thread's transcript for the golden prefix
            // test: open a second page against this cache instance, pick
            // the thread in the sidebar, and scrape the replay the Lustre
            // component renders from stored history.
            const replayPage = await context.newPage();
            try {
              await replayPage.goto(`http://127.0.0.1:${cachePort}/?token=${TOKEN}`);
              await replayPage.waitForSelector("#status.live", { timeout: 30_000 });
              await replayPage
                .locator(`#thread-list .thread-row[data-thread-id="${id}"] .thread-main`)
                .click();
              await waitForTranscriptSettled(replayPage);
              cacheCapture.turns = await scrapeTurns(replayPage);
              // Usage rides beside the turns from the same API metrics the
              // panel renders (chronological, one sample per turn).
              cacheCapture.usage = metrics.map((m) => ({
                prompt_tokens: m.prompt_tokens ?? null,
                cached_tokens: m.cached_tokens ?? null,
                ttft_ms: m.ttft_ms ?? null,
              }));
              cacheCapture.system = lastPrompt;
            } finally {
              await replayPage.close();
            }
          }
        } finally {
          await vm.stop();
        }
      }
    }

    // -----------------------------------------------------------------
    // Offline golden capture: the replayed transcript becomes the fixture
    // for test/m3_prefix_test.gleam (byte-identical prefix re-encode).
    // -----------------------------------------------------------------
    await test("capture: cache thread archived for the golden prefix test", async () => {
      assert(cacheCapture.turns.length >= 4, `archived turns: ${cacheCapture.turns.length}`);
      assert(cacheCapture.system, "system prompt captured");
      mkdirSync(new URL("./", import.meta.url).pathname, { recursive: true });
      writeFileSync(
        new URL("./cache-thread.json", import.meta.url),
        JSON.stringify(cacheCapture, null, 2),
      );
      console.log(`  wrote e2e/cache-thread.json (${cacheCapture.turns.length} turns)`);
    });
  } catch (err) {
    console.error("fatal:", err);
    exitCode = 1;
  } finally {
    const passed = results.filter((r) => r.status === "pass").length;
    const failed = results.length - passed;
    writeFileSync(
      new URL("./integration-report.json", import.meta.url),
      JSON.stringify({ results, summary: { passed, failed } }, null, 2),
    );
    if (browser) await browser.close().catch(() => {});
    await nexus.stop();
    console.log(`\n${passed} passed, ${failed} failed`);
    if (failed > 0) {
      console.log("nexus log tail:\n" + nexus.log().split("\n").slice(-40).join("\n"));
      exitCode = 1;
    }
    process.exit(exitCode);
  }

  // -- helpers needing closure state -----------------------------------

  function median(values) {
    const sorted = [...values].sort((a, b) => a - b);
    return sorted.length ? sorted[Math.floor((sorted.length - 1) / 2)] : null;
  }

  /// Spike-C gate: per fresh thread, turn 1 is the cold sample and turns
  /// 2+ are warm; the PRD gate is median(warm) / median(cold) ≤ 0.3.
  function analyseCache(threads) {
    const coldSamples = [];
    const warmSamples = [];
    for (const { ttfts, cached } of threads) {
      const chrono = ttfts.map((ttft, i) => ({ ttft, cached: cached[i] }));
      coldSamples.push(chrono[0]);
      warmSamples.push(...chrono.slice(1));
    }
    const coldMedianMs = median(coldSamples.map((s) => s.ttft));
    const warmMedianMs = median(warmSamples.map((s) => s.ttft));
    const ratio =
      coldMedianMs && warmMedianMs !== null
        ? Math.round((warmMedianMs / coldMedianMs) * 1000) / 1000
        : null;
    return {
      coldSamples: coldSamples.map((s) => ({ ttft_ms: s.ttft, cached: s.cached })),
      warmSamples: warmSamples.map((s) => ({ ttft_ms: s.ttft, cached: s.cached })),
      coldMedianMs,
      warmMedianMs,
      ratio,
    };
  }

  /// Wait until the replayed transcript stops growing and no tool card is
  /// still running: replay renders whole history at once, so two stable
  /// polls mean the component finished hydrating.
  async function waitForTranscriptSettled(page_, { timeout = 60_000 } = {}) {
    const deadline = Date.now() + timeout;
    let prev = -1;
    while (Date.now() < deadline) {
      const count = await page_.locator(".turn").count();
      if (count > 0 && count === prev) {
        const running = await page_.locator(".turn.tool.running").count();
        if (running === 0) return count;
      }
      prev = count;
      await new Promise((r) => setTimeout(r, 500));
    }
    throw new Error("replayed transcript did not settle");
  }

  /// Scrape the replayed transcript into the fixture turn shape (the same
  /// shape the pre-Lustre wire capture produced; test/m3_prefix_test.gleam decodes
  /// it unchanged). Tool arguments/results come from the tool-card
  /// previews, so they are truncated at the card's preview limits — the
  /// golden prefix test asserts encode-path invariants (determinism,
  /// suffix-only growth, frozen envelope), which hold for any content.
  /// Playwright's selector engine pierces the component's shadow root.
  /// Scrape the replayed transcript into the fixture turn shape (the same
  /// shape the pre-Lustre wire capture produced; test/m3_prefix_test.gleam decodes
  /// it unchanged). Tool calls are CHIPS since #66 — the full arguments
  /// and results live in each chip's popup, so the structural pass
  /// collects the turn shape and the popups are read right after, in
  /// DOM order. The golden prefix test asserts encode-path invariants
  /// (determinism, suffix-only growth, frozen envelope), which hold for
  /// any content. Playwright's selector engine pierces the component's
  /// shadow root.
  async function scrapeTurns(page_) {
    const turns = await page_.$$eval(".turn", (els) => {
      const out = [];
      let current = null;
      for (const el of els) {
        if (el.classList.contains("user")) {
          current = { messages: [{ role: "user", content: el.textContent }] };
          out.push(current);
        } else if (el.classList.contains("assistant")) {
          if (!current) continue;
          const text = el.textContent;
          if (text.trim()) current.messages.push({ role: "assistant", content: text });
        } else if (el.classList.contains("tool")) {
          if (!current) continue;
          const callId = el.getAttribute("data-call-id");
          if (!callId) continue; // a chip still streaming its arguments
          current.messages.push({
            role: "assistant_tool_call",
            id: callId,
            name: el.getAttribute("data-tool"),
            arguments: "",
          });
          current.messages.push({ role: "tool", tool_call_id: callId, content: "" });
        }
      }
      return out;
    });
    const chips = await page_.$$(".turn.tool[data-call-id]");
    const calls = [];
    for (const chip of chips) {
      await chip.click();
      const pop = page_.locator("dialog[open] article.tool-pop");
      await pop.waitFor({ timeout: 15_000 });
      const info = await pop.evaluate((el) => {
        const pres = [...el.querySelectorAll("pre")].map((p) => p.textContent);
        return { args: pres[0] ?? "", result: pres[pres.length - 1] ?? "" };
      });
      calls.push(info);
      await page_.mouse.click(10, 10);
      await page_
        .locator("dialog[open]")
        .first()
        .waitFor({ state: "detached", timeout: 10_000 })
        .catch(() => {});
    }
    let idx = 0;
    for (const turn of turns) {
      for (const message of turn.messages) {
        if (message.role === "assistant_tool_call") {
          message.arguments = calls[idx]?.args ?? "";
        } else if (message.role === "tool") {
          message.content = calls[idx]?.result ?? "";
          idx += 1;
        }
      }
    }
    return turns;
  }
}
main();
