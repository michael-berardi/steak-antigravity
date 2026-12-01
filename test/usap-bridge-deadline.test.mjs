// Deadline, argument validation, stale-bridge and route-notice tests for lib/usap-bridge.mjs.
// No real Pi, Steak Pi, agy or network: a stand-in SDK module drives the spawned bridge.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  BRIDGE_STATE_DIR,
  DEFAULT_CALL_DEADLINE_MS,
  MAX_HUB_WAIT_MS,
  ROUTE_NOTICE_DIR,
  ROUTE_NOTICE_MAX_BYTES,
  ROUTE_NOTICE_REFRESH_MS,
  boundRouteNoticeText,
  bridgeStateRecord,
  createInstalledVersionProbe,
  createRouteNoticeRefresher,
  deadlineMarginMs,
  extractRouteAvailabilityLine,
  extractRunId,
  hubWaitBudgetMs,
  resolveCallDeadlineMs,
  routeNoticePath,
  staleBridgeNote,
  sweepStaleBridgeFiles,
  validateToolArguments,
} from "../lib/usap-bridge.mjs";

const ROOT = fileURLToPath(new URL("../", import.meta.url));
const SESSION_UUID = "1f0e0d0c-0b0a-4908-8706-050403020101";
const HUB_ACTIONS = ["list", "status", "wait", "cancel", "send", "redirect", "inbox", "resume", "diagnose", "routes", "record-outcome"];

// Neutral mirrors of the published Steak Pi schemas (shape only: required fields, enums,
// additionalProperties: false, and the runId rule stated in its description).
function subagentsSchema() {
  return {
    type: "object",
    additionalProperties: false,
    required: ["goal", "tasks"],
    properties: {
      goal: { type: "string" },
      model: { type: "string" },
      profile: { type: "string" },
      harness: { type: "string", enum: ["pi", "stand-in"] },
      tasks: { type: "array", minItems: 1, items: { type: "object" } },
      timeoutMs: { type: "integer" },
      background: { type: "boolean", default: false },
      routeReason: { type: "string" },
    },
  };
}

function hubSchema(actions = HUB_ACTIONS) {
  return {
    type: "object",
    additionalProperties: false,
    required: ["action"],
    properties: {
      action: { type: "string", enum: [...actions] },
      runId: { type: "string", description: "Required for every action except list and routes. Resume explicitly continues only unfinished checkpointed tasks." },
      taskId: { type: "string" },
      mode: { type: "string", enum: ["next", "all"] },
      timeoutMs: { type: "integer" },
      limit: { type: "integer" },
      to: { type: "string" },
      body: { type: "string" },
    },
  };
}

const FAKE_SDK_SOURCE = `
import * as path from "node:path";
const env = process.env;
const AGENT_DIR = env.FAKE_AGENT_DIR;
const READY_DELAY_MS = Number(env.FAKE_READY_DELAY_MS || 0);
const DISPATCH_DELAY_MS = Number(env.FAKE_DISPATCH_DELAY_MS || 0);
const DISPATCH_REJECT = env.FAKE_DISPATCH_REJECT === "1";
const RUN_ID = env.FAKE_RUN_ID || "run-fake-1";
const HOP = env.FAKE_DISPATCH_HOP === "1";
const HUB_WAIT_STATE = env.FAKE_HUB_WAIT_STATE || "running";
const HUB_WAIT_MS = Number(env.FAKE_HUB_WAIT_MS || 0);
const SCHEMAS = env.FAKE_SCHEMAS ? JSON.parse(env.FAKE_SCHEMAS) : null;
const ROUTE_LINE = env.FAKE_ROUTE_LINE || "";
const NO_ROUTE_HOOK = env.FAKE_NO_ROUTE_HOOK === "1";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
let probes = 0;

export function getAgentDir() { return AGENT_DIR; }
export class DefaultResourceLoader { async reload() { await sleep(READY_DELAY_MS); } }
export class SessionManager {
  static create() { return { getSessionFile: () => path.join(AGENT_DIR, "sessions", "host.json") }; }
  static open(file) { return { getSessionFile: () => file }; }
}

function definition(name) {
  return {
    name,
    description: "stand-in " + name,
    parameters: SCHEMAS ? SCHEMAS[name] : { type: "object" },
    async execute(toolCallId, args, signal, onUpdate) {
      process.stderr.write("FAKE_EXEC " + name + " " + JSON.stringify(args) + "\\n");
      if (name === "ultraterm_subagents") {
        await sleep(DISPATCH_DELAY_MS);
        if (DISPATCH_REJECT) throw new Error("stand-in dispatch failed late");
        const task = { taskId: "t1", label: "L", state: "running", ...(HOP ? { routeFallbacks: ["route-a->route-b"] } : {}) };
        return {
          content: [{ type: "text", text: "Started USAP run " + RUN_ID + " · stand-in: t1" }],
          details: { run: { runId: RUN_ID, state: "running", tasks: [task] } },
        };
      }
      if (args.action === "wait") {
        const ms = HUB_WAIT_STATE === "running" ? args.timeoutMs : Math.min(args.timeoutMs, HUB_WAIT_MS);
        await sleep(ms);
        const taskState = HUB_WAIT_STATE === "running" ? "running" : HUB_WAIT_STATE;
        return {
          content: [{ type: "text", text: "run " + args.runId + " " + HUB_WAIT_STATE }],
          details: { action: "wait", run: { runId: args.runId, state: HUB_WAIT_STATE, tasks: [{ taskId: "t1", label: "L", state: taskState }] }, timedOut: HUB_WAIT_STATE === "running" },
        };
      }
      return { content: [{ type: "text", text: "hub " + args.action + " ok" }], details: {} };
    },
  };
}

export function createAgentSession() {
  const extensionRunner = { createContext: () => ({}) };
  if (!NO_ROUTE_HOOK) {
    extensionRunner.emitBeforeAgentStart = async (prompt, images, options) => {
      probes += 1;
      const base = options.forceSystemPrompt;
      const line = ROUTE_LINE.replace(/^USAP route availability:/, "USAP route availability: probe " + probes + ";");
      return { messages: [], systemPromptOptions: { ...options, forceSystemPrompt: ROUTE_LINE ? base + "\\n\\n" + line : base } };
    };
  }
  return {
    session: {
      modelRegistry: { find: () => ({ id: "stand-in-parent" }) },
      setModel: async () => {},
      getToolDefinition: (name) => definition(name),
      subscribe: () => {},
      dispose: () => {},
      extensionRunner,
    },
  };
}
`;

// Spawn the bridge (or a copy of it under `pluginRoot`), feed `lines` ([atMs, line]), run
// `probes` ([atMs, fn(dataDir, pid)]) while it is alive, close stdin at closeAfterMs.
async function runBridge({ lines = [], probes = [], closeAfterMs = 1500, env = {}, timeoutMs = 20_000, pluginRoot = ROOT, after = null }) {
  const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-deadline-"));
  const agentDir = join(dir, "agent");
  const dataDir = join(dir, "data");
  mkdirSync(join(agentDir, "sessions"), { recursive: true });
  const sdkPath = join(dir, "stand-in-pi-sdk.mjs");
  writeFileSync(sdkPath, FAKE_SDK_SOURCE);
  const started = Date.now();
  const child = spawn(
    process.execPath,
    ["--no-warnings", join(pluginRoot, "lib/usap-bridge.mjs"), sdkPath, ROOT, dataDir, SESSION_UUID, "antigravity"],
    {
      cwd: dir,
      env: { ...process.env, FAKE_AGENT_DIR: agentDir, STEAK_ANTIGRAVITY_PARENT_PID: "", STEAK_ANTIGRAVITY_WORKSPACE_CWD: dir, ...env },
      stdio: ["pipe", "pipe", "pipe"],
    }
  );
  const messages = [];
  let buffered = "";
  child.stdout.on("data", (chunk) => {
    buffered += chunk.toString("utf8");
    let index;
    while ((index = buffered.indexOf("\n")) >= 0) {
      const line = buffered.slice(0, index);
      buffered = buffered.slice(index + 1);
      // Every stdout line must be JSON-RPC: diagnostics belong on stderr.
      if (line.trim()) messages.push({ at: Date.now() - started, message: JSON.parse(line) });
    }
  });
  const stderrChunks = [];
  child.stderr.on("data", (chunk) => stderrChunks.push(chunk));
  const exited = new Promise((resolve) => child.on("close", (code, signal) => resolve({ code, signal })));
  const probed = [];
  const timers = [
    ...lines.map(([at, line]) => setTimeout(() => {
      try {
        child.stdin.write(`${line}\n`);
      } catch {
        // Bridge already gone.
      }
    }, at)),
    ...probes.map(([at, fn], index) => setTimeout(() => {
      try {
        probed[index] = { value: fn(dataDir, child.pid) };
      } catch (error) {
        probed[index] = { error };
      }
    }, at)),
    setTimeout(() => {
      try {
        child.stdin.end();
      } catch {
        // Bridge already gone.
      }
    }, closeAfterMs),
  ];
  const killer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
  try {
    const { code, signal } = await exited;
    assert.equal(buffered.trim(), "", "stdout must end with a complete JSON-RPC line");
    const afterValue = after ? after(dataDir, child.pid) : undefined;
    return { code, signal, messages, stderr: Buffer.concat(stderrChunks).toString("utf8"), probed, after: afterValue };
  } finally {
    clearTimeout(killer);
    for (const timer of timers) clearTimeout(timer);
    rmSync(dir, { recursive: true, force: true });
  }
}

const call = (id, name, args, meta) =>
  JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args, ...(meta ? { _meta: meta } : {}) } });
const replyTo = (messages, id) => messages.filter((entry) => entry.message.id === id);
const textOf = (entry) => entry.message.result.content.map((part) => part.text).join("\n");
const execArgs = (stderr, name) =>
  stderr
    .split("\n")
    .filter((line) => line.startsWith(`FAKE_EXEC ${name} `))
    .map((line) => JSON.parse(line.slice(`FAKE_EXEC ${name} `.length)));
const realSchemas = (actions) => JSON.stringify({ ultraterm_subagents: subagentsSchema(), ultraterm_hub: hubSchema(actions) });
const DISPATCH = { goal: "g", tasks: [{ label: "t", task: "do it" }], profile: "stand-in" };

describe("tools/call hard deadline", () => {
  it("keeps the budget at ~150 s and only lets the env override shorten it", () => {
    assert.equal(DEFAULT_CALL_DEADLINE_MS, 150_000);
    assert.ok(DEFAULT_CALL_DEADLINE_MS < 180_000, "must stay under Antigravity's 3-minute MCP timeout");
    assert.equal(resolveCallDeadlineMs({}), 150_000);
    assert.equal(resolveCallDeadlineMs({ STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "1500" }), 1500);
    assert.equal(resolveCallDeadlineMs({ STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "900000" }), 150_000);
    for (const bad of ["", "abc", "-5", "10", "NaN"]) {
      assert.equal(resolveCallDeadlineMs({ STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: bad }), 150_000, bad);
    }
  });

  it("clamps hub wait to min(120 s, remaining budget minus a margin)", () => {
    assert.equal(deadlineMarginMs(150_000), 10_000);
    assert.equal(hubWaitBudgetMs(undefined, 150_000, 150_000), MAX_HUB_WAIT_MS);
    assert.equal(hubWaitBudgetMs(600_000, 150_000, 150_000), 120_000);
    assert.equal(hubWaitBudgetMs(600_000, 100_000, 150_000), 90_000);
    assert.equal(hubWaitBudgetMs(5_000, 100_000, 150_000), 5_000);
    assert.equal(hubWaitBudgetMs(undefined, 5_000, 150_000), 0);
    assert.equal(hubWaitBudgetMs(-1, 150_000, 150_000), 0);
  });

  it("extracts run ids from details or the extension's start text", () => {
    assert.equal(extractRunId({ details: { run: { runId: "r-1" } } }), "r-1");
    assert.equal(extractRunId({ details: { runId: "r-2" } }), "r-2");
    assert.equal(extractRunId({ content: [{ type: "text", text: "Started USAP run r-3. Workers run." }] }), "r-3");
    assert.equal(extractRunId({ details: { run: { runId: "bad id; rm" } } }), "");
    assert.equal(extractRunId(null), "");
  });

  it("replies UsapCallDeadline during a slow cold start and never dispatches late (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "600", FAKE_READY_DELAY_MS: "1500" },
      lines: [[50, call(1, "ultraterm_subagents", DISPATCH)]],
      closeAfterMs: 2600,
    });
    assert.equal(code, 0, stderr);
    const replies = replyTo(messages, 1);
    assert.equal(replies.length, 1);
    assert.ok(replies[0].at < 1400, `cold-start deadline reply took ${replies[0].at}ms`);
    assert.equal(replies[0].message.result.isError, true);
    assert.match(textOf(replies[0]), /^UsapCallDeadline: the USAP bridge was still starting .*nothing was dispatched/);
    assert.deepEqual(execArgs(stderr, "ultraterm_subagents"), [], "a call answered at the deadline must never dispatch later");
    assert.doesNotMatch(stderr, /UnhandledPromiseRejection|unhandled rejection/i);
  });

  it("answers a launch-phase dispatch with UsapCallDeadline, consumes the late result, and still writes its pointer (spawn)", async () => {
    const parentPid = String(process.pid);
    const { code, messages, stderr, after } = await runBridge({
      env: {
        STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "700",
        FAKE_DISPATCH_DELAY_MS: "1400",
        FAKE_DISPATCH_HOP: "1",
        FAKE_RUN_ID: "run-late-1",
        STEAK_ANTIGRAVITY_PARENT_PID: parentPid,
      },
      lines: [[50, call(2, "ultraterm_subagents", DISPATCH, { progressToken: "p2" })]],
      closeAfterMs: 2600,
      after: (dataDir) => readFileSync(join(dataDir, "usap-events", `${parentPid}.jsonl`), "utf8"),
    });
    assert.equal(code, 0, stderr);
    const replies = replyTo(messages, 2);
    assert.equal(replies.length, 1, "exactly one reply; the late result is never written to stdout");
    assert.ok(replies[0].at < 1300, `launch deadline reply took ${replies[0].at}ms`);
    assert.equal(replies[0].message.result.isError, false, "an in-flight dispatch is not reported as a failure");
    const text = textOf(replies[0]);
    assert.match(text, /^UsapCallDeadline: ultraterm_subagents is still launching/);
    assert.match(text, /not cancelled/);
    assert.match(text, /`ultraterm_hub list` will show the run/);
    const replyIndex = messages.findIndex((entry) => entry.message.id === 2);
    assert.equal(messages.slice(replyIndex + 1).length, 0, "nothing (not even progress) after the reply");
    assert.match(stderr, /late result of ultraterm_subagents run run-late-1 after the 1s call deadline/);
    const records = after.split("\n").filter(Boolean).map((line) => JSON.parse(line));
    assert.ok(records.some((record) => record.kind === "route_hop" && record.runIds.includes("run-late-1")), after);
    assert.equal(execArgs(stderr, "ultraterm_subagents")[0].background, true);
  });

  it("logs a late rejection to stderr instead of leaving it unhandled (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "600", FAKE_DISPATCH_DELAY_MS: "1000", FAKE_DISPATCH_REJECT: "1" },
      lines: [[50, call(3, "ultraterm_subagents", DISPATCH)]],
      closeAfterMs: 2000,
    });
    assert.equal(code, 0, stderr);
    assert.equal(replyTo(messages, 3).length, 1);
    assert.match(stderr, /late failure of ultraterm_subagents after the 1s call deadline \(already answered\): stand-in dispatch failed late/);
    assert.doesNotMatch(stderr, /UnhandledPromiseRejection|unhandled rejection/i);
  });

  it("honours background:false as a bounded wait that returns the runId while the run keeps going (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "1500", FAKE_HUB_WAIT_STATE: "running", FAKE_RUN_ID: "run-fg-1", FAKE_SCHEMAS: realSchemas() },
      lines: [[50, call(4, "ultraterm_subagents", { ...DISPATCH, background: false })]],
      closeAfterMs: 2400,
    });
    assert.equal(code, 0, stderr);
    const [dispatched] = execArgs(stderr, "ultraterm_subagents");
    assert.equal(dispatched.background, true, "the wave is dispatched in the background");
    const waits = execArgs(stderr, "ultraterm_hub");
    assert.ok(waits.length >= 1);
    assert.equal(waits[0].action, "wait");
    assert.equal(waits[0].runId, "run-fg-1");
    assert.equal(waits[0].mode, "all");
    assert.ok(waits[0].timeoutMs <= 1350 && waits[0].timeoutMs >= 1000, `wait budget ${waits[0].timeoutMs}`);
    const replies = replyTo(messages, 4);
    assert.equal(replies.length, 1);
    assert.ok(replies[0].at < 1650, `bounded wait replied at ${replies[0].at}ms`);
    assert.equal(replies[0].message.result.isError, false, "an unfinished run is a successful reply, not an error");
    const text = textOf(replies[0]);
    assert.match(text, /USAP run run-fg-1 is still running after a bounded \d+s foreground wait/);
    assert.match(text, /It was not cancelled/);
    assert.match(text, /`ultraterm_hub status` \(runId run-fg-1\)/);
    assert.match(text, /`steak-antigravity usap-wait run-fg-1`/);
    assert.doesNotMatch(stderr, /"action":"cancel"/, "the deadline never cancels the run");
  });

  it("returns the settled run when a background:false wave finishes inside the budget (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "3000", FAKE_HUB_WAIT_STATE: "done", FAKE_HUB_WAIT_MS: "150", FAKE_RUN_ID: "run-fg-2" },
      lines: [[50, call(5, "ultraterm_subagents", { ...DISPATCH, background: false })]],
      closeAfterMs: 1500,
    });
    assert.equal(code, 0, stderr);
    const replies = replyTo(messages, 5);
    assert.equal(replies.length, 1);
    const text = textOf(replies[0]);
    assert.match(text, /^✓ Subagents · 1 done/);
    assert.match(text, /run run-fg-2 done/);
    assert.doesNotMatch(text, /still running|usap-wait/);
  });

  it("clamps an explicit hub wait to the remaining call budget (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS: "1500", FAKE_HUB_WAIT_STATE: "done", FAKE_HUB_WAIT_MS: "50" },
      lines: [[50, call(6, "ultraterm_hub", { action: "wait", runId: "run-x", timeoutMs: 600_000 })]],
      closeAfterMs: 1200,
    });
    assert.equal(code, 0, stderr);
    const [wait] = execArgs(stderr, "ultraterm_hub");
    assert.ok(wait.timeoutMs <= 1350 && wait.timeoutMs >= 1000, `hub wait ${wait.timeoutMs}`);
    assert.equal(replyTo(messages, 6)[0].message.result.isError, false);
  });
});

describe("tools/call argument validation", () => {
  const sub = subagentsSchema();
  const hub = hubSchema();

  it("turns the live malformed calls into named, corrective errors", () => {
    const check = (tool, schema, args) => validateToolArguments(tool, schema, args);
    assert.deepEqual(check("ultraterm_subagents", sub, { action: "dispatch", name: "n", cwd: "/tmp" }), {
      ok: false,
      message: "MissingTasks: ultraterm_subagents needs goal and tasks[1..N]; action/name/cwd are not parameters",
    });
    assert.deepEqual(check("ultraterm_hub", hub, { action: "status", limit: 5 }), {
      ok: false,
      message: "MissingRunId: status needs runId (ultraterm_hub list shows run ids)",
    });
    assert.deepEqual(check("ultraterm_hub", hub, { action: "abort", runId: "r1" }), {
      ok: false,
      message: `InvalidHubAction: "abort" is not an action; valid: ${HUB_ACTIONS.join(", ")}; to stop a run use cancel`,
    });
    const result = check("ultraterm_hub", hub, { action: "result", runId: "r1" });
    assert.equal(result.ok, false);
    assert.match(result.message, /^InvalidHubAction: "result" is not an action; valid: list, status, .*; to read a run's result use status$/);
    assert.deepEqual(check("ultraterm_hub", hub, { operation: "wait", runId: "r1" }), {
      ok: false,
      message: 'UnknownArgument: "operation" (did you mean action?)',
    });
  });

  it("reads valid actions from the schema at runtime, not a hardcoded copy", () => {
    const custom = hubSchema(["list", "peek", "halt"]);
    const result = validateToolArguments("ultraterm_hub", custom, { action: "abort", runId: "r" });
    assert.equal(result.message, 'InvalidHubAction: "abort" is not an action; valid: list, peek, halt');
    assert.equal(validateToolArguments("ultraterm_hub", custom, { action: "peek", runId: "r" }).ok, true);
  });

  it("never rejects arguments the schema allows", () => {
    for (const args of [
      { ...DISPATCH },
      { ...DISPATCH, background: false, model: "stand-in/model", routeReason: "a long enough route reason", timeoutMs: 60_000 },
      { goal: "g", tasks: [{ label: "a", task: "b" }], harness: "pi" },
    ]) {
      assert.deepEqual(validateToolArguments("ultraterm_subagents", sub, args), { ok: true, args }, JSON.stringify(args));
    }
    for (const args of [
      { action: "list" },
      { action: "routes" },
      { action: "status", runId: "r1" },
      { action: "wait", runId: "r1", mode: "all", timeoutMs: 5000 },
      { action: "send", runId: "r1", to: "#run", body: "hi" },
    ]) {
      assert.deepEqual(validateToolArguments("ultraterm_hub", hub, args), { ok: true, args }, JSON.stringify(args));
    }
    // An open stand-in schema checks nothing extra.
    assert.equal(validateToolArguments("ultraterm_hub", { type: "object" }, {}).ok, true);
  });

  it("names the remaining schema violations", () => {
    assert.equal(validateToolArguments("ultraterm_hub", hub, []).message, "InvalidArguments: ultraterm_hub arguments must be a JSON object (got an array).");
    assert.match(validateToolArguments("ultraterm_hub", hub, {}).message, /^MissingArgument: ultraterm_hub needs action \(one of: list, status/);
    assert.match(validateToolArguments("ultraterm_hub", hub, { action: "status", runId: "r", colour: "x" }).message, /^UnknownArgument: "colour" is not a parameter of ultraterm_hub; valid: action, runId/);
    assert.equal(validateToolArguments("ultraterm_hub", hub, { action: "wait", runId: "r", mode: "every" }).message, 'InvalidArgument: mode must be one of next, all (got "every")');
    assert.equal(validateToolArguments("ultraterm_subagents", sub, { tasks: [{}] }).message, "MissingArgument: ultraterm_subagents needs goal");
    assert.equal(validateToolArguments("ultraterm_hub", hub, { action: "status", runId: "r", runid: "x" }).message, 'UnknownArgument: "runid" (did you mean runId?)');
  });

  it("uses the SDK's validator when the loaded SDK exports one", () => {
    const coerced = validateToolArguments("ultraterm_hub", hub, { action: "list", limit: "5" }, (tool, toolCall) => {
      assert.equal(tool.parameters, hub);
      return { ...toolCall.arguments, limit: Number(toolCall.arguments.limit) };
    });
    assert.deepEqual(coerced, { ok: true, args: { action: "list", limit: 5 } });
    const rejected = validateToolArguments("ultraterm_hub", hub, { action: "list" }, () => {
      throw new Error('Validation failed for tool "ultraterm_hub":\n  - limit: must be integer\n\nReceived arguments:\n{"secret": 1}');
    });
    assert.equal(rejected.ok, false);
    assert.match(rejected.message, /^InvalidArguments: Validation failed for tool "ultraterm_hub": - limit: must be integer$/);
  });

  it("returns the corrective error over stdio without executing the tool (spawn)", async () => {
    const { code, messages, stderr } = await runBridge({
      env: { FAKE_SCHEMAS: realSchemas() },
      lines: [
        [50, call(1, "ultraterm_subagents", { action: "dispatch", name: "n", cwd: "/tmp" })],
        [80, call(2, "ultraterm_hub", { action: "status", limit: 5 })],
        [110, call(3, "ultraterm_hub", { action: "abort", runId: "r1" })],
        [140, call(4, "ultraterm_hub", { operation: "wait", runId: "r1" })],
        [170, call(5, "ultraterm_hub", { action: "list" })],
      ],
      closeAfterMs: 1200,
    });
    assert.equal(code, 0, stderr);
    const expectations = {
      1: /^MissingTasks: ultraterm_subagents needs goal and tasks\[1\.\.N\]; action\/name\/cwd are not parameters$/,
      2: /^MissingRunId: status needs runId \(ultraterm_hub list shows run ids\)$/,
      3: /^InvalidHubAction: "abort" is not an action; valid: list, status, .*record-outcome; to stop a run use cancel$/,
      4: /^UnknownArgument: "operation" \(did you mean action\?\)$/,
    };
    for (const [id, rx] of Object.entries(expectations)) {
      const [entry] = replyTo(messages, Number(id));
      assert.equal(entry.message.result.isError, true, `call ${id}`);
      assert.match(entry.message.result.content[0].text, rx);
    }
    assert.equal(replyTo(messages, 5)[0].message.result.isError, false);
    assert.deepEqual(execArgs(stderr, "ultraterm_subagents"), []);
    assert.deepEqual(execArgs(stderr, "ultraterm_hub"), [{ action: "list" }]);
  });
});

describe("stale bridge detection", () => {
  it("names a bridge older than the installed plugin", () => {
    assert.equal(staleBridgeNote("0.5.2", "0.5.2"), "");
    assert.equal(staleBridgeNote("0.5.2", null), "");
    const note = staleBridgeNote("0.5.1", "0.5.3");
    assert.match(note, /^StaleBridge: this pane's USAP bridge runs steak-antigravity 0\.5\.1, older than the installed plugin 0\.5\.3; relaunching this agy pane loads the new bridge/);
    assert.equal(note.includes("\n"), false, "one line");
    assert.match(staleBridgeNote("0.5.3", "0.5.1"), /different from the installed plugin 0\.5\.1/);
    const record = bridgeStateRecord({ pid: 42, parentPid: "7", version: "0.5.2", startedAt: 1_800_000_000_000, pluginRoot: "/x" });
    assert.deepEqual(record, { bridgePid: 42, parentPid: 7, version: "0.5.2", startedAt: 1_800_000_000, pluginRoot: "/x" });
    assert.equal(bridgeStateRecord({ parentPid: "not-a-pid" }).parentPid, null);
  });

  it("re-reads plugin.json only when it changes", () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-probe-"));
    try {
      const file = join(dir, "plugin.json");
      writeFileSync(file, JSON.stringify({ version: "0.5.2" }));
      const probe = createInstalledVersionProbe(file);
      assert.deepEqual(probe(), { version: "0.5.2" });
      assert.equal(probe(), probe(), "unchanged file: cached result");
      writeFileSync(file, JSON.stringify({ version: "0.6.0" }));
      const later = new Date(Date.now() + 5000);
      utimesSync(file, later, later);
      assert.deepEqual(probe(), { version: "0.6.0" });
      rmSync(file);
      assert.match(probe().error, /cannot stat .*plugin\.json/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("records its version per PID, flags a newer installed plugin.json, and removes the record on exit (spawn)", async () => {
    const copy = mkdtempSync(join(tmpdir(), "steak-antigravity-plugin-copy-"));
    try {
      mkdirSync(join(copy, "lib"));
      copyFileSync(join(ROOT, "lib/usap-bridge.mjs"), join(copy, "lib/usap-bridge.mjs"));
      copyFileSync(join(ROOT, "package.json"), join(copy, "package.json"));
      const plugin = JSON.parse(readFileSync(join(ROOT, "plugin.json"), "utf8"));
      writeFileSync(join(copy, "plugin.json"), JSON.stringify(plugin));
      const { code, messages, stderr, probed, after } = await runBridge({
        pluginRoot: copy,
        lines: [
          [300, call(1, "ultraterm_hub", { action: "list" })],
          [800, call(2, "ultraterm_hub", { action: "list" })],
        ],
        probes: [
          [250, (dataDir, pid) => {
            const file = join(dataDir, BRIDGE_STATE_DIR, `${pid}.json`);
            return { record: JSON.parse(readFileSync(file, "utf8")), mode: statSync(file).mode & 0o777, dirMode: statSync(join(dataDir, BRIDGE_STATE_DIR)).mode & 0o777 };
          }],
          [550, () => writeFileSync(join(copy, "plugin.json"), JSON.stringify({ ...plugin, version: "99.0.0" }))],
        ],
        closeAfterMs: 1300,
        after: (dataDir, pid) => existsSync(join(dataDir, BRIDGE_STATE_DIR, `${pid}.json`)),
      });
      assert.equal(code, 0, stderr);
      const state = probed[0].value;
      assert.ok(state, String(probed[0].error));
      assert.equal(state.record.version, plugin.version);
      assert.equal(state.record.pluginRoot, realpathSync(copy));
      assert.equal(state.mode, 0o600);
      assert.equal(state.dirMode, 0o700);
      const first = replyTo(messages, 1)[0].message.result.content;
      assert.ok(first.every((part) => !part.text.startsWith("StaleBridge")), "same version: no note");
      const second = replyTo(messages, 2)[0].message.result.content;
      assert.match(second.at(-1).text, new RegExp(`^StaleBridge: this pane's USAP bridge runs steak-antigravity ${plugin.version.replaceAll(".", "\\.")}, older than the installed plugin 99\\.0\\.0`));
      assert.equal(after, false, "the per-PID record is removed on exit");
    } finally {
      rmSync(copy, { recursive: true, force: true });
    }
  });

  it("sweeps dead-PID bridge records and route notices but keeps live ones", async () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-sweep-"));
    try {
      for (const sub of [BRIDGE_STATE_DIR, ROUTE_NOTICE_DIR]) {
        mkdirSync(join(dir, sub), { recursive: true });
        writeFileSync(join(dir, sub, `${process.pid}.json`), "{}");
        writeFileSync(join(dir, sub, "999999999.json"), "{}");
      }
      const removed = await sweepStaleBridgeFiles(dir);
      assert.equal(removed, 2);
      for (const sub of [BRIDGE_STATE_DIR, ROUTE_NOTICE_DIR]) {
        assert.ok(existsSync(join(dir, sub, `${process.pid}.json`)));
        assert.ok(!existsSync(join(dir, sub, "999999999.json")));
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("USAP route availability notice", () => {
  it("extracts and bounds the line Steak Pi's hook appends", () => {
    const sentinel = "[probe]";
    const line = "USAP route availability: route-a: up; route-b: COOLING until Mon 10:00. Next usable route: route-a.";
    assert.equal(extractRouteAvailabilityLine(`${sentinel}\n\n${line}`, sentinel), line);
    assert.equal(extractRouteAvailabilityLine(sentinel, sentinel), "");
    assert.equal(extractRouteAvailabilityLine(`${sentinel}\n\nsomething else`, sentinel), "");
    const long = boundRouteNoticeText(`USAP route availability: ${"é".repeat(3000)}`);
    assert.ok(Buffer.byteLength(long, "utf8") <= ROUTE_NOTICE_MAX_BYTES);
    assert.ok(long.endsWith("…"));
    assert.equal(boundRouteNoticeText("a\nb\u0007c"), "a b c");
    assert.equal(ROUTE_NOTICE_REFRESH_MS, 5 * 60 * 1000);
    assert.equal(routeNoticePath("/d", "123"), join("/d", ROUTE_NOTICE_DIR, "123.json"));
    assert.equal(routeNoticePath("/d", ""), null);
    assert.equal(routeNoticePath("/d", "../x"), null);
  });

  it("writes atomically, removes the notice when the line disappears, and names failures", async () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-notice-"));
    try {
      const filePath = join(dir, ROUTE_NOTICE_DIR, "4242.json");
      let next = "USAP route availability: route-a: up.";
      const logged = [];
      const refresher = createRouteNoticeRefresher({ filePath, probe: async () => next, logger: (m) => logged.push(m), now: () => 1_800_000_000_500 });
      await refresher.refresh();
      assert.deepEqual(JSON.parse(readFileSync(filePath, "utf8")), { at: 1_800_000_000, text: "USAP route availability: route-a: up." });
      assert.equal(statSync(filePath).mode & 0o777, 0o600);
      assert.equal(statSync(join(dir, ROUTE_NOTICE_DIR)).mode & 0o777, 0o700);
      next = "";
      await refresher.refresh();
      assert.equal(existsSync(filePath), false, "no line: no stale notice left behind");
      const failing = createRouteNoticeRefresher({ filePath, probe: async () => { throw new Error("router down"); }, logger: (m) => logged.push(m) });
      await failing.refresh();
      assert.deepEqual(logged, ["RouteNoticeUnavailable: router down"]);
      next = "USAP route availability: route-b: up.";
      await refresher.refresh();
      refresher.cleanupSync();
      assert.equal(existsSync(filePath), false, "removed on cleanup");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("publishes the hosted extension's own line per parent PID and removes it on exit (spawn)", async () => {
    const parentPid = String(process.pid);
    const read = (dataDir) => {
      const file = join(dataDir, ROUTE_NOTICE_DIR, `${parentPid}.json`);
      return {
        notice: JSON.parse(readFileSync(file, "utf8")),
        mode: statSync(file).mode & 0o777,
        dirMode: statSync(join(dataDir, ROUTE_NOTICE_DIR)).mode & 0o777,
      };
    };
    const { code, stderr, probed, after } = await runBridge({
      env: { STEAK_ANTIGRAVITY_PARENT_PID: parentPid, FAKE_ROUTE_LINE: `USAP route availability: route-a: up; ${"x".repeat(3000)}` },
      lines: [[500, call(1, "ultraterm_hub", { action: "list" })]],
      probes: [
        [400, read],
        [900, read],
      ],
      closeAfterMs: 1300,
      after: (dataDir) => existsSync(join(dataDir, ROUTE_NOTICE_DIR, `${parentPid}.json`)),
    });
    assert.equal(code, 0, stderr);
    const first = probed[0].value;
    assert.ok(first, String(probed[0].error));
    assert.deepEqual(Object.keys(first.notice).sort(), ["at", "text"]);
    assert.ok(Number.isInteger(first.notice.at) && Math.abs(first.notice.at - Date.now() / 1000) < 60);
    assert.match(first.notice.text, /^USAP route availability: probe \d+; route-a: up; x+…$/);
    assert.ok(Buffer.byteLength(first.notice.text, "utf8") <= 2048);
    assert.equal(first.mode, 0o600);
    assert.equal(first.dirMode, 0o700);
    // The refresh after the hub call re-ran the hook (the stand-in numbers each probe).
    assert.notEqual(probed[1].value.notice.text.slice(0, 40), first.notice.text.slice(0, 40));
    assert.equal(after, false, "the notice is removed when the bridge exits");
  });

  it("names RouteNoticeUnavailable when the loaded SDK cannot run the hook (spawn)", async () => {
    const parentPid = String(process.pid);
    const { code, stderr, after } = await runBridge({
      env: { STEAK_ANTIGRAVITY_PARENT_PID: parentPid, FAKE_NO_ROUTE_HOOK: "1" },
      closeAfterMs: 700,
      after: (dataDir) => existsSync(join(dataDir, ROUTE_NOTICE_DIR, `${parentPid}.json`)),
    });
    assert.equal(code, 0, stderr);
    assert.match(stderr, /RouteNoticeUnavailable: the loaded Pi SDK exposes no extensionRunner\.emitBeforeAgentStart/);
    assert.equal(after, false);
  });
});
