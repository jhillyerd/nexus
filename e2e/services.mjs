//// Controlled services for the e2e browser suite (validation only — never
//// part of the Nexus runtime):
////
////   1. fake Bifrost  — an OpenAI-compatible SSE server playing scripted
////      scenarios (text / slow / fetch / search / loop / disconnect /
////      ratelimit / verbose / highusage / overflow, plus utility and
////      cache-piggybacked compaction summarization)
////      so the UI's tool rendering, loop chip, stop, guard, fault rollback,
////      and context-compaction behaviour are deterministic. It also records
////      every chat request body verbatim, which lets the suite assert
////      byte-identical prefix growth turn-over-turn.
////   2. doc server    — the web_fetch target under our control.
////   3. searxng stub  — a SearxNG-compatible `/search?format=json` endpoint.
////
//// All servers bind 127.0.0.1 on ephemeral ports and are closed by the
//// caller.

import { createServer } from "node:http";

/// How many reasoning fragments the `case:reasoning_long` scenario streams.
/// Batched across deterministic gates (`reasoning_long:paused`, `:resume`,
/// `:reopen`, `:finish`) so browser.spec.mjs observes every follow/pause/
/// resume/reopen/resize transition without wall-clock races. Exported so the
/// suite's committed-tail check (`step ${REASONING_LONG_STEPS - 1}:`) moves
/// with the loop bound instead of failing as an opaque poll timeout.
export const REASONING_LONG_STEPS = 60;

/// Must mirror `src/nexus/thread/utility.gleam` `utility_token_cap` (and
/// `e2e/browser.spec.mjs` `UTILITY_DELTA`): utility title/tags side calls are
/// identified — and excluded from the 429 fault gate — by this exact cap.
const UTILITY_MAX_COMPLETION_TOKENS = 512;

export function startServices() {
  return new Promise((resolve, reject) => {
    const mcpHttpSecretToken = "mcp-e2e-secret-token";
    const mcpHttpSessionId = "mcp-e2e-session-1";
    const state = {
      requests: [],
      utilityTimeline: [],
      mcpHttpRequests: [],
      failRateLimit: true,
      gates: new Map(),
    };

    const getOrCreateGate = (name) => {
      let g = state.gates.get(name);
      if (!g) {
        let release;
        let markReached;
        const promise = new Promise((r) => {
          release = r;
        });
        const reached = new Promise((r) => {
          markReached = r;
        });
        g = { promise, release, reached, markReached, released: false };
        state.gates.set(name, g);
      }
      return g;
    };

    const armGate = (name) => {
      const prev = state.gates.get(name);
      if (prev && !prev.released) {
        prev.released = true;
        prev.markReached();
        prev.release();
      }
      state.gates.delete(name);
      getOrCreateGate(name);
    };

    const releaseGate = (name) => {
      const g = state.gates.get(name);
      if (g && !g.released) {
        g.released = true;
        g.markReached();
        g.release();
      }
    };

    const releaseAllGates = () => {
      for (const g of state.gates.values()) {
        if (!g.released) {
          g.released = true;
          g.markReached();
          g.release();
        }
      }
    };

    const gateReached = (name, timeoutMs = 30_000) => {
      const g = getOrCreateGate(name);
      let timer;
      return Promise.race([
        g.reached,
        new Promise((_, reject) => {
          timer = setTimeout(
            () => reject(new Error(`gateReached(${name}) timed out after ${timeoutMs}ms`)),
            timeoutMs,
          );
        }),
      ]).finally(() => clearTimeout(timer));
    };

    const doc = createServer((req, res) => {
      const url = new URL(req.url, "http://127.0.0.1");
      if (url.pathname === "/doc.json") {
        // The <script> string proves previews are inert text nodes.
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            marker: "nexus-e2e-doc",
            note: "<script>alert('never executed')</script>",
          }),
        );
        return;
      }
      if (url.pathname === "/loop") {
        res.writeHead(200, { "content-type": "text/plain" });
        res.end("loop round content\n");
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });

    const searx = createServer((req, res) => {
      const url = new URL(req.url, "http://127.0.0.1");
      if (url.pathname === "/search") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            query: url.searchParams.get("q"),
            results: [
              {
                title: "nexus-e2e stub title",
                url: "https://stub.example/nexus",
                content: "stub snippet with <b>markup</b>",
              },
            ],
          }),
        );
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });

    const bifrost = createServer((req, res) => {
      const url = new URL(req.url, "http://127.0.0.1");
      if (req.method === "GET" && url.pathname === "/v1/models") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            data: [{ id: "smart", max_model_len: 131072 }, { id: "fast" }],
          }),
        );
        return;
      }
      if (req.method === "POST" && url.pathname === "/v1/chat/completions") {
        let body = "";
        req.on("data", (chunk) => (body += chunk));
        req.on("end", () => {
          state.requests.push({ url: url.pathname, body });
          playScenario(res, JSON.parse(body), state);
        });
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });

    const mcpHttp = createServer((req, res) => {
      const url = new URL(req.url, "http://127.0.0.1");
      if (url.pathname !== "/mcp") {
        res.writeHead(404);
        res.end("not found");
        return;
      }
      const sessionId = mcpHttpSessionId;
      const reqHeaders = { ...req.headers };
      if (reqHeaders["authorization"] !== `Bearer ${mcpHttpSecretToken}`) {
        state.mcpHttpRequests.push({
          method: req.method,
          headers: reqHeaders,
          body: null,
          rejected: 401,
        });
        res.writeHead(401, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "unauthorized" }));
        return;
      }

      if (req.method === "DELETE") {
        state.mcpHttpRequests.push({
          method: "DELETE",
          headers: reqHeaders,
          body: null,
        });
        res.writeHead(204, { "mcp-session-id": sessionId });
        res.end();
        return;
      }

      if (req.method !== "POST") {
        res.writeHead(405);
        res.end("method not allowed");
        return;
      }

      let raw = "";
      req.on("data", (chunk) => (raw += chunk));
      req.on("end", () => {
        let parsed = null;
        try {
          parsed = JSON.parse(raw);
        } catch {
          res.writeHead(400, { "content-type": "application/json" });
          res.end(JSON.stringify({ error: "invalid json" }));
          return;
        }
        state.mcpHttpRequests.push({
          method: "POST",
          rpcMethod: parsed.method ?? null,
          headers: reqHeaders,
          body: parsed,
        });

        if (parsed.method === "initialize") {
          res.writeHead(200, {
            "content-type": "application/json",
            "mcp-session-id": sessionId,
            "mcp-protocol-version": "2025-06-18",
          });
          res.end(
            JSON.stringify({
              jsonrpc: "2.0",
              id: parsed.id,
              result: {
                protocolVersion: "2025-06-18",
                capabilities: { tools: {} },
                serverInfo: { name: "e2e-http-mcp", version: "1.0.0" },
              },
            }),
          );
          return;
        }

        if (parsed.method === "notifications/initialized") {
          res.writeHead(202, { "mcp-session-id": sessionId });
          res.end();
          return;
        }

        if (parsed.method === "tools/list") {
          res.writeHead(200, {
            "content-type": "application/json",
            "mcp-session-id": sessionId,
          });
          res.end(
            JSON.stringify({
              jsonrpc: "2.0",
              id: parsed.id,
              result: {
                tools: [
                  {
                    name: "echo_json",
                    description: "Echo a message over application/json",
                    inputSchema: {
                      type: "object",
                      properties: { message: { type: "string" } },
                      required: ["message"],
                    },
                  },
                  {
                    name: "echo_sse",
                    description: "Echo a message over text/event-stream SSE",
                    inputSchema: {
                      type: "object",
                      properties: { message: { type: "string" } },
                      required: ["message"],
                    },
                  },
                ],
              },
            }),
          );
          return;
        }

        if (parsed.method === "tools/call") {
          const toolName = parsed.params?.name;
          const message = String(parsed.params?.arguments?.message ?? "");
          if (toolName === "echo_json") {
            res.writeHead(200, {
              "content-type": "application/json",
              "mcp-session-id": sessionId,
            });
            res.end(
              JSON.stringify({
                jsonrpc: "2.0",
                id: parsed.id,
                result: {
                  content: [
                    {
                      type: "text",
                      text: JSON.stringify({
                        mode: "json",
                        message,
                        xss: "<script>alert('mcp-http')</script>",
                      }),
                    },
                  ],
                  isError: false,
                },
              }),
            );
            return;
          }
          if (toolName === "echo_sse") {
            res.writeHead(200, {
              "content-type": "text/event-stream",
              "cache-control": "no-cache",
              "mcp-session-id": sessionId,
            });
            res.write(": heartbeat\n\n");
            res.write(
              `data: ${JSON.stringify({
                jsonrpc: "2.0",
                method: "notifications/progress",
                params: { progress: 1, total: 1 },
              })}\n\n`,
            );
            res.write(
              `data: ${JSON.stringify({
                jsonrpc: "2.0",
                id: parsed.id,
                result: {
                  content: [
                    {
                      type: "text",
                      text: JSON.stringify({ mode: "sse", message }),
                    },
                  ],
                  isError: false,
                },
              })}\n\n`,
            );
            res.end();
            return;
          }
        }

        res.writeHead(200, {
          "content-type": "application/json",
          "mcp-session-id": sessionId,
        });
        res.end(
          JSON.stringify({
            jsonrpc: "2.0",
            id: parsed.id ?? null,
            error: { code: -32601, message: `unknown method: ${parsed.method}` },
          }),
        );
      });
    });

    const servers = [doc, searx, bifrost, mcpHttp];
    let pending = servers.length;
    const ports = {};
    servers.forEach((server) => {
      server.on("error", reject);
      server.listen(0, "127.0.0.1", () => {
        pending -= 1;
        if (pending === 0) {
          state.docPort = doc.address().port;
          resolve({
            docPort: doc.address().port,
            searxPort: searx.address().port,
            bifrostPort: bifrost.address().port,
            mcpHttpPort: mcpHttp.address().port,
            mcpHttpSecretToken,
            mcpHttpSessionId,
            requests: state.requests,
            utilityTimeline: state.utilityTimeline,
            mcpHttpRequests: state.mcpHttpRequests,
            setRateLimitFail: (flag) => {
              state.failRateLimit = Boolean(flag);
            },
            armGate,
            releaseGate,
            releaseAllGates,
            gateReached,
            close: () => {
              releaseAllGates();
              return Promise.all(
                servers.map(
                  (s) => new Promise((done) => s.close(() => done())),
                ),
              );
            },
          });
        }
      });
    });
  });
}

// ---------------------------------------------------------------------------
// Scripted model scenarios
// ---------------------------------------------------------------------------

function sse(res, obj) {
  res.write(`data: ${JSON.stringify(obj)}\n\n`);
}

function chunk(delta, finish = null) {
  return {
    id: "chatcmpl-e2e",
    object: "chat.completion.chunk",
    created: 1,
    model: "smart",
    choices: [{ index: 0, delta, finish_reason: finish }],
  };
}

function usageChunk({
  prompt_tokens = 1000,
  completion_tokens = 12,
  cached_tokens = 800,
} = {}) {
  // Usage rides without include_usage on real Bifrost; mirror that.
  return {
    id: "chatcmpl-e2e",
    object: "chat.completion.chunk",
    created: 1,
    model: "smart",
    choices: [],
    usage: {
      prompt_tokens,
      completion_tokens,
      total_tokens: prompt_tokens + completion_tokens,
      prompt_tokens_details: { cached_tokens },
    },
  };
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/// Pause a scripted scenario at a named gate if (and only if) the test armed
/// it. Unarmed or already-released gates resolve immediately, and a client
/// disconnect (`res` close) also unblocks the wait so cancelled turns never
/// leak dangling handlers.
async function waitGate(state, name, res) {
  const g = state.gates.get(name);
  if (!g || g.released) return;
  g.markReached();
  if (!res || res.destroyed || res.writableEnded) return;
  await new Promise((resolve) => {
    const done = () => {
      res.off("close", done);
      resolve();
    };
    res.once("close", done);
    g.promise.then(done);
  });
}

async function playScenario(res, request, state) {
  const lastUserIndex = request.messages.findLastIndex((m) => m.role === "user");
  const lastUser = request.messages[lastUserIndex];
  const userText = String(lastUser?.content ?? "");
  const isUtility = request.max_completion_tokens === UTILITY_MAX_COMPLETION_TOKENS;
  const isCompaction =
    !isUtility &&
    request.max_completion_tokens !== undefined &&
    userText.startsWith("Compact the conversation above into ");
  const hasCompacted = request.messages.some(
    (m) =>
      m.role === "user" &&
      String(m.content ?? "").startsWith("[Earlier conversation compacted]"),
  );
  const scenario = /case:(\w+)/.exec(userText)?.[1] ?? "text";

  // Non-200 / rate-limit chaos scenario (verification plan Phase 2):
  // returns HTTP 429 before SSE headers while `state.failRateLimit` is true
  // (covering both the initial streaming request and openai.gleam's buffered
  // status-probe re-run). Clearing the flag lets a retry of the exact same
  // prompt succeed with a byte-identical prefix.
  if (!isUtility && !isCompaction && scenario === "ratelimit" && state.failRateLimit) {
    res.writeHead(429, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: { message: "rate limit exceeded" } }));
    return;
  }

  // Context-length overflow scenario (context-compaction plan Phase 3):
  // returns HTTP 400 `context_length_exceeded` until a compaction checkpoint
  // appears in the request window, after which the automatic retry succeeds.
  if (!isUtility && !isCompaction && scenario === "overflow" && !hasCompacted) {
    res.writeHead(400, { "content-type": "application/json" });
    res.end(
      JSON.stringify({
        error: {
          message:
            "This model's maximum context length is 4096 tokens. However, your messages resulted in 5200 tokens (context_length_exceeded).",
        },
      }),
    );
    return;
  }

  res.writeHead(200, {
    "content-type": "text/event-stream",
    "cache-control": "no-cache",
  });
  // `: heartbeat` comments like real Bifrost sends.
  res.write(": heartbeat\n\n");

  // Round 2 of a scenario starts once this user message has been answered
  // with a tool result — earlier turns' tool messages don't count.
  const hasToolResult = request.messages
    .slice(lastUserIndex + 1)
    .some((m) => m.role === "tool");
  const callId = `call_${state.requests.length}`;

  const streamText = async (text, { delay = 25, split = " " } = {}) => {
    for (const part of text.split(split)) {
      sse(res, chunk({ content: part + (split === " " ? " " : "") }));
      if (delay) await sleep(delay);
    }
  };

  const streamToolCall = async (name, argsString) => {
    // First fragment carries id + name, second the arguments — two deltas,
    // like the real backends.
    sse(res, chunk({ tool_calls: [{ index: 0, id: callId, type: "function", function: { name, arguments: "" } }] }));
    await sleep(20);
    sse(res, chunk({ tool_calls: [{ index: 0, function: { arguments: argsString } }] }));
    await sleep(20);
    sse(res, chunk({}, "tool_calls"));
  };

  const finish = (usageOverrides) => {
    sse(res, usageChunk(usageOverrides));
    res.write("data: [DONE]\n\n");
    res.end();
  };

  // Nexus's once-per-thread utility branch (utility-titles plan §4.1,
  // utility-tags plan §3.1): the request is a thread's frozen turn
  // envelope plus exactly one generation-side delta —
  // max_completion_tokens: 512, browser.spec.mjs's UTILITY_DELTA — so
  // that is how the fake recognizes it. The scripted reply speaks the
  // two-line protocol: line 1 the title, line 2 a comma-separated tag
  // list LED by a <script> payload tag so the suite can prove the UI
  // renders model tags as inert text nodes (the parser keeps the first
  // two corpus-absent tags — the K cap — so the payload must come first
  // to land). The first utility reply is held on the `"utility:first"` gate
  // when armed so the suite can save a manual tag set before the apply lands
  // (the store guard must then refuse it).
  if (isUtility) {
    // Timeline entry: when the branch request arrived and when its held
    // reply finished streaming. The freeze test uses the pair to prove
    // the manual tag save really preceded the apply (the premise of the
    // race it stages) instead of assuming the ordering.
    const timing = { requestedAt: Date.now(), completedAt: null };
    state.utilityTimeline.push(timing);
    if (state.utilityTimeline.length === 1) {
      await waitGate(state, "utility:first", res);
    }
    if (res.destroyed || res.writableEnded) return;
    sse(res, chunk({ role: "assistant", content: "" }));
    await streamText("Fix login redirect loop");
    sse(res, chunk({ content: "\n" }));
    await streamText("<script>alert('utility tag')</script>, login, bug, auth");
    sse(res, chunk({}, "stop"));
    finish();
    timing.completedAt = Date.now();
    return;
  }

  // Cache-piggybacked compaction summarization call (context-compaction plan
  // §5.3): streams a decoy `reasoning_content` chunk (which `compaction.run`
  // must drop so CoT never leaks into stored summaries) followed by a compact
  // structured summary carrying any `/compact <focus>` note plus a `<script>`
  // payload to verify inert Lustre text rendering inside `<details>`.
  if (isCompaction) {
    const focusMatch = /Preserve detail especially regarding:\s*([\s\S]+)$/.exec(userText);
    const focus = focusMatch ? focusMatch[1].trim() : null;
    const summary = [
      "## Goal & Constraints",
      focus ? `Focus preserved: ${focus}` : "Keep earlier work compact.",
      "## Decisions & Completed Work",
      "Compacted prior exchange (<script>alert('compaction xss')</script>).",
    ].join("\n");
    sse(res, chunk({ role: "assistant", reasoning_content: "compaction-secret-cot " }));
    await sleep(10);
    await streamText(summary, { delay: 5 });
    sse(res, chunk({}, "stop"));
    finish({ prompt_tokens: 900, completion_tokens: 40, cached_tokens: 850 });
    return;
  }

  switch (scenario) {
    case "text": {
      sse(res, chunk({ role: "assistant", content: "" }));
      await streamText("Plain answer from the scripted model.");
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "reasoning": {
      // DeepSeek-R1 / vLLM shape: reasoning_content fragments stream before
      // any content, so the UI's live thinking block is exercised live and
      // the committed block above. Held at `reasoning:live` while the test
      // observes the open live block.
      sse(res, chunk({ role: "assistant", reasoning_content: "" }));
      for (const part of ["weighing ", "the "]) {
        sse(res, chunk({ reasoning_content: part }));
        await sleep(10);
      }
      await waitGate(state, "reasoning:live", res);
      if (res.destroyed || res.writableEnded) return;
      for (const part of ["evidence ", "carefully "]) {
        sse(res, chunk({ reasoning_content: part }));
        await sleep(10);
      }
      await streamText("Reasoned answer from the scripted model.");
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "reasoning_long": {
      // Same reasoning_content shape, batched across deterministic gates so
      // browser.spec.mjs asserts follow, scroll-up pause, paused-growth,
      // resume, collapse/reopen, and viewport-restore-while-streaming without
      // wall-clock races.
      sse(res, chunk({ role: "assistant", reasoning_content: "" }));
      const emitRange = async (start, end) => {
        for (let i = start; i < end; i++) {
          if (res.destroyed || res.writableEnded) return false;
          sse(
            res,
            chunk({
              reasoning_content: `step ${i}: weighing the evidence carefully, line by line\n`,
            }),
          );
          await sleep(5);
        }
        return true;
      };
      if (!(await emitRange(0, 20))) return;
      await waitGate(state, "reasoning_long:paused", res);
      if (!(await emitRange(20, 32))) return;
      await waitGate(state, "reasoning_long:resume", res);
      if (!(await emitRange(32, 44))) return;
      await waitGate(state, "reasoning_long:reopen", res);
      if (!(await emitRange(44, 52))) return;
      await waitGate(state, "reasoning_long:finish", res);
      if (!(await emitRange(52, REASONING_LONG_STEPS))) return;
      await streamText("Reasoned answer from the scripted model.");
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "slow": {
      sse(res, chunk({ role: "assistant", content: "" }));
      for (let i = 0; i < 3; i++) {
        if (res.destroyed || res.writableEnded) return;
        sse(res, chunk({ content: `word${i} ` }));
        await sleep(10);
      }
      await waitGate(state, "slow:stop", res);
      for (let i = 3; i < 40; i++) {
        if (res.destroyed || res.writableEnded) return;
        sse(res, chunk({ content: `word${i} ` }));
        await sleep(50);
      }
      if (res.destroyed || res.writableEnded) return;
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "fetch": {
      const target = /https?:\/\/\S+/.exec(userText)?.[0] ?? "http://127.0.0.1/doc.json";
      if (!hasToolResult) {
        await streamText("Checking that URL now.");
        await streamToolCall("web_fetch", JSON.stringify({ url: target }));
        finish();
      } else {
        await waitGate(state, "fetch:round2", res);
        if (res.destroyed || res.writableEnded) return;
        await streamText("Fetch complete: the document says nexus-e2e-doc.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    case "fetchslow": {
      // fetch held at `fetchslow:round2` before the final round's text, so
      // the browser can reload MID-TURN with round 1's tool card already
      // broadcast — the in-flight replay (thread display mirror) case.
      const target = /https?:\/\/\S+/.exec(userText)?.[0] ?? "http://127.0.0.1/doc.json";
      if (!hasToolResult) {
        await streamText("Checking that URL now.");
        await streamToolCall("web_fetch", JSON.stringify({ url: target }));
        finish();
      } else {
        await waitGate(state, "fetchslow:round2", res);
        if (res.destroyed || res.writableEnded) return;
        await streamText("Fetch complete: the document says nexus-e2e-doc.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    case "search": {
      if (!hasToolResult) {
        await streamText("Searching.");
        await streamToolCall("searxng__search", JSON.stringify({ query: "controlled query" }));
        finish();
      } else {
        await streamText("Search complete: nexus-e2e stub title found.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    case "loop": {
      // Never a final answer: every round issues another tool call, so the
      // iteration guard must trip (used against the max=2 instance).
      await streamToolCall("web_fetch", JSON.stringify({ url: `http://127.0.0.1:${state.docPort ?? 1}/loop` }));
      finish();
      return;
    }
    case "disconnect": {
      // Mid-stream disconnect chaos scenario (verification plan Phase 2):
      // stream partial tokens so the live bubble renders, then drop the TCP
      // connection abruptly without sending the chunked terminator or [DONE]
      // so the client sees a transport error and rolls back uncommitted lines.
      sse(res, chunk({ role: "assistant", content: "" }));
      await streamText("Partial uncommitted text before drop", { delay: 40 });
      await sleep(100);
      res.socket?.destroy();
      return;
    }
    case "ratelimit": {
      // Reached only once `state.failRateLimit` is cleared for the retry.
      sse(res, chunk({ role: "assistant", content: "" }));
      await streamText("Recovered after rate limit.");
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "verbose": {
      // Substantial reply (~1,200 bytes) so compacting an earlier turn shrinks
      // the active request window below `before_bytes` even with checkpoint
      // framing overhead.
      sse(res, chunk({ role: "assistant", content: "" }));
      const paragraph =
        "Detailed architecture notes covering schema invariants, request framing, " +
        "prefix-cache boundaries, and replay fidelity across restarts. ";
      await streamText(paragraph.repeat(9).trim(), { delay: 2 });
      sse(res, chunk({}, "stop"));
      finish();
      return;
    }
    case "highusage": {
      // Reports 3,500 active tokens (85% of a 4,096-token bot budget): lights
      // up `.usage-pill.warn` (>= 80%) and crosses the post-turn
      // auto-compaction trigger (`trigger_at = 2,560`).
      sse(res, chunk({ role: "assistant", content: "" }));
      await streamText("High-usage turn complete.", { delay: 5 });
      sse(res, chunk({}, "stop"));
      finish({ prompt_tokens: 3400, completion_tokens: 100, cached_tokens: 2800 });
      return;
    }
    case "overflow": {
      // Reached only on the automatic post-compaction retry once
      // `[Earlier conversation compacted]` sits in `request.messages`.
      sse(res, chunk({ role: "assistant", content: "" }));
      await streamText("Recovered after context overflow.", { delay: 5 });
      sse(res, chunk({}, "stop"));
      finish({ prompt_tokens: 600, completion_tokens: 20, cached_tokens: 0 });
      return;
    }
    case "relay": {
      // Bots P3c bot-to-bot delivery smoke (issue #97): round 1 relays the
      // named note via the bot_message tool (only bot-default toolsets
      // carry it — a plain thread has no bot identity to send from),
      // round 2 answers after the receipt. The user text after the marker
      // is `<to bot name>|<note text>` — bot names may contain spaces, so
      // the target is everything before the first `|` (cubic PR review).
      const relay = /case:relay\s+([^|]+)\|([\s\S]+)/.exec(userText);
      if (!hasToolResult) {
        await streamText("Relaying.");
        await streamToolCall(
          "bot_message",
          JSON.stringify({ to: relay?.[1] ?? "nobody", text: relay?.[2] ?? "" }),
        );
        finish();
      } else {
        await streamText("Relay complete: the receipt came back.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    case "mcp_json": {
      if (!hasToolResult) {
        await streamText("Calling remote HTTP MCP JSON tool.");
        await streamToolCall(
          "remote_http__echo_json",
          JSON.stringify({ message: "hello-json" }),
        );
        finish();
      } else {
        await streamText("MCP JSON tool complete: hello-json.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    case "mcp_sse": {
      if (!hasToolResult) {
        await streamText("Calling remote HTTP MCP SSE tool.");
        await streamToolCall(
          "remote_http__echo_sse",
          JSON.stringify({ message: "hello-sse" }),
        );
        finish();
      } else {
        await streamText("MCP SSE tool complete: hello-sse.");
        sse(res, chunk({}, "stop"));
        finish();
      }
      return;
    }
    default: {
      await streamText("Unknown case marker; answering plainly.");
      sse(res, chunk({}, "stop"));
      finish();
    }
  }
}
