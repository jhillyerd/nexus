// Throwaway critique-evidence dump (NOT committed): boots a minimal nexus
// against the compose Postgres, seeds a provider, opens the Settings view,
// and dumps the shadow-expanded DOM in three states (bots tab, providers
// tab, add-bot dialog open, add-provider dialog open) at desktop width.
// Used by the Wave 6+7 re-critique's detector pass.
import { spawn } from "node:child_process";
import { writeFileSync } from "node:fs";
import { chromium } from "playwright";
import { pgEnvFromUrl, resetDatabase } from "./lib.mjs";

const ROOT = new URL("..", import.meta.url).pathname;
const TOKEN = "e2e-token";
const ENC_KEY = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
const PORT = 18099;
const base = `http://127.0.0.1:${PORT}`;
const DATABASE_URL =
  process.env.E2E_DATABASE_URL ?? "postgres://nexus@127.0.0.1:5433/nexus";

const pgEnv = pgEnvFromUrl(DATABASE_URL);

function run(cmd, args, env = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, {
      cwd: ROOT,
      env: { ...process.env, ...pgEnv, ...env },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("exit", (code) =>
      code === 0 ? resolve(out) : reject(new Error(`${cmd} failed: ${out}`)),
    );
  });
}

function startNexus() {
  const env = {
    ...process.env,
    NEXUS_ENCRYPTION_KEY: ENC_KEY,
    NEXUS_HTTP_BIND: "127.0.0.1",
    NEXUS_HTTP_PORT: String(PORT),
    NEXUS_UI_TOKEN: TOKEN,
    NEXUS_MAX_TOOL_ITERATIONS: "8",
    NEXUS_WORKSPACE_ROOT: "",
    ...pgEnv,
  };
  const child = spawn("gleam", ["run"], {
    cwd: ROOT,
    env,
    stdio: ["ignore", "pipe", "pipe"],
    detached: true,
  });
  return child;
}

function killTree(child) {
  try {
    process.kill(-child.pid, "SIGTERM");
  } catch {
    try {
      child.kill("SIGTERM");
    } catch {}
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function dumpState(page, name) {
  const html = await page.evaluate(async () => {
    const host = document.querySelector("lustre-server-component");
    const root = host?.shadowRoot;
    if (!root) return null;
    // Inline the stylesheets so offline detector runs see resolved
    // custom properties and color rules.
    const sheets = [];
    for (const n of document.querySelectorAll('link[rel="stylesheet"]')) {
      try {
        const res = await fetch(n.href);
        const css = await res.text();
        sheets.push(`<style data-from="${n.getAttribute("href")}">${css}</style>`);
      } catch {
        sheets.push(n.outerHTML);
      }
    }
    for (const n of document.querySelectorAll("style")) sheets.push(n.outerHTML);
    return `<!doctype html><html><head>${sheets.join("\n")}</head><body><div id="app">${root.innerHTML}</div></body></html>`;
  });
  if (html === null) throw new Error("no shadow root");
  writeFileSync(`/tmp/critique-${name}.html`, html);
  console.log(`dumped /tmp/critique-${name}.html (${html.length} bytes)`);
}

const reset = resetDatabase(DATABASE_URL); // must run before dev_seed
await reset;
await run("gleam", ["run", "-m", "nexus/dev_seed"], {
  DATABASE_URL,
  NEXUS_ENCRYPTION_KEY: ENC_KEY,
  NEXUS_SEED_PROVIDER_NAME: "bifrost",
  NEXUS_SEED_PROVIDER_BASE_URL: "http://127.0.0.1:9/v1",
  NEXUS_SEED_PROVIDER_API_KEY: "",
});

const nexus = startNexus();
let browser;
try {
  let up = false;
  for (let i = 0; i < 60 && !up; i++) {
    await sleep(1000);
    try {
      const res = await fetch(`${base}/?token=${TOKEN}`);
      up = res.ok;
    } catch {}
  }
  if (!up) {
    console.error("server did not come up");
    process.exit(1);
  }
  browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
  await page.goto(`${base}/?token=${TOKEN}`);
  await page.waitForSelector("#status.live", { timeout: 15_000 });
  await page.click("#settings");
  await page.waitForSelector("#layout.settings-mode", { timeout: 10_000 });
  await page.waitForTimeout(500);
  await dumpState(page, "bots-tab");
  await page.click("#tab-providers");
  await page.waitForTimeout(500);
  await dumpState(page, "providers-tab");
  await page.click("#add-provider");
  await page.waitForTimeout(500);
  await dumpState(page, "add-provider-dialog");
  // Clean dialog: Esc closes (the discard guard only arms when dirty).
  await page.keyboard.press("Escape");
  await page.waitForTimeout(300);
  await page.click("#tab-bots");
  await page.waitForTimeout(300);
  await page.click("#add-bot");
  await page.waitForTimeout(800);
  await dumpState(page, "add-bot-dialog");
  // Tools tab of the open add-bot dialog (data-tab=scoped min-height).
  await page.click("#add-bot-tab-tools");
  await page.waitForTimeout(800);
  await dumpState(page, "add-bot-tools-tab");
  console.log("done");
} finally {
  if (browser) await browser.close();
  killTree(nexus);
}
