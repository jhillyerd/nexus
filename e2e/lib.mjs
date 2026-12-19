//// Shared Postgres harness helpers for the deterministic e2e suites
//// (browser.spec.mjs, node.spec.mjs — validation only).

import { spawn, spawnSync } from "node:child_process";
import { existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

/// Canonical table truncation list covering every mutable schema table across
/// `0001_initial.sql` through `0011_mcp_http_transport.sql`. Kept in one place
/// so the e2e suites cannot drift when new tables are added.
export const E2E_TRUNCATE_SQL =
  "truncate thread_message, workspace, node_grant, node, thread, bot, provider, plugin, mcp_server, account_session, api_key, account cascade;";

/// Derive Nexus's `NEXUS_PG_*` environment variables from a PostgreSQL URL so
/// every suite respects `E2E_DATABASE_URL` uniformly (local docker compose on
/// 5433 vs CI's postgres:17 service on 5432 with password).
export function pgEnvFromUrl(databaseUrl) {
  const pg = new URL(databaseUrl);
  return {
    NEXUS_PG_HOST: pg.hostname,
    NEXUS_PG_PORT: pg.port || "5432",
    NEXUS_PG_DATABASE: pg.pathname.slice(1),
    NEXUS_PG_USER: decodeURIComponent(pg.username),
    ...(pg.password ? { NEXUS_PG_PASSWORD: decodeURIComponent(pg.password) } : {}),
  };
}

/// Reset the shared e2e database to a clean slate before booting Nexus.
export function resetDatabase(databaseUrl) {
  return new Promise((resolve, reject) => {
    const child = spawn("psql", ["-q", databaseUrl, "-c", E2E_TRUNCATE_SQL], {
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("error", (err) =>
      reject(
        new Error(
          `psql not found (${err.message}) — it ships with the Postgres the suite already requires`,
        ),
      ),
    );
    child.on("close", (code) =>
      code === 0
        ? resolve()
        : reject(new Error(`database reset failed (${code}):\n${out}`)),
    );
  });
}

const builtRoots = new Set();

/// Build the dev Erlang artefacts once per test-runner process before launching
/// BEAM directly. `gleam build` is incremental (a fast no-op when already
/// fresh), so running it unconditionally avoids silently booting stale BEAM
/// files after local edits or branch switches while still avoiding concurrent
/// `gleam run` build-lock contention across multiple instances.
export function ensureBeamBuilt(root) {
  if (builtRoots.has(root)) return;
  const res = spawnSync("gleam", ["build"], { cwd: root, stdio: "inherit" });
  if (res.status !== 0) {
    throw new Error(`gleam build failed (${res.status ?? res.error})`);
  }
  builtRoots.add(root);
}

/// Build `erl` CLI arguments to boot a compiled Gleam module directly from
/// `build/dev/erlang/*/ebin`, avoiding concurrent `gleam run` build-lock
/// contention when multiple Nexus instances start in parallel.
export function beamArgs(root, moduleName = "nexus") {
  ensureBeamBuilt(root);
  const erlangDir = join(root, "build", "dev", "erlang");
  const pa = readdirSync(erlangDir)
    .map((dir) => join(erlangDir, dir, "ebin"))
    .filter((ebin) => existsSync(ebin));
  return [
    "-pa",
    ...pa,
    "-noshell",
    "-eval",
    `'nexus@@main':run('${moduleName}').`,
  ];
}

/// Seed an enabled compiled-in plugin row (non-secret settings only) directly
/// in Postgres before booting Nexus, matching Settings → Plugins persistence.
export function seedPlugin(databaseUrl, name, settings) {
  const settingsJson = JSON.stringify(settings).replace(/'/g, "''");
  const safeName = String(name).replace(/'/g, "''");
  const sql = `insert into plugin (name, enabled, settings_json, secrets_encrypted, key_version)
    values ('${safeName}', true, '${settingsJson}', null, 1)
    on conflict (name) do update set enabled = excluded.enabled, settings_json = excluded.settings_json, updated_at = now();`;
  return new Promise((resolve, reject) => {
    const child = spawn("psql", ["-q", databaseUrl, "-c", sql], {
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("error", (err) =>
      reject(new Error(`psql not found (${err.message})`)),
    );
    child.on("close", (code) =>
      code === 0
        ? resolve()
        : reject(new Error(`seedPlugin(${name}) failed (${code}):\n${out}`)),
    );
  });
}
