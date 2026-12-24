// Provider-neutral USAP stdio MCP bridge for Antigravity CLI (agy).
//
// Hosts Steak Pi's own USAP extension (extensions/ultraterm-subagents.ts)
// inside a headless Pi SDK session and exposes its real `ultraterm_subagents`
// and `ultraterm_hub` tools over stdio MCP.
//
// Provider neutrality: carries no hardcoded model names, provider preferences,
// fallback chains, or paid-route grants. Explicit arguments win; omitted
// model/profile validates that `~/.config/ultraterm/routing.json` declares a
// default or worker chain and leaves model/profile unset for Steak Pi to resolve.
//
// Antigravity adaptation: `ultraterm_subagents` defaults to `background: true`,
// `ultraterm_hub wait` is capped at MAX_HUB_WAIT_MS, and every tools/call replies within
// a hard CALL_DEADLINE_MS budget, so no USAP call outlives Antigravity's 3-minute MCP
// tool-call timeout or blocks the parent's parallel work.
//
// argv: <pi-sdk-entry> <steak-pi-root> <plugin-data-dir> <session-id> <parent-model>
// stdout carries JSON-RPC only; diagnostics go to stderr.
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { constants as fsConstants, existsSync, promises as fs, realpathSync, statSync, readFileSync, lstatSync, unlinkSync } from "node:fs";
import * as path from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath, pathToFileURL } from "node:url";

const PLUGIN_VERSION = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")).version;
if (typeof PLUGIN_VERSION !== "string" || !PLUGIN_VERSION.trim()) {
  throw new Error("steak-antigravity-usap: missing valid version in package.json");
}
// The plugin.json this bridge was loaded with; compared on every tools/call with the
// plugin.json now on disk so a pane left running across an upgrade says so.
const PLUGIN_JSON_PATH = fileURLToPath(new URL("../plugin.json", import.meta.url));
const MAX_PLUGIN_JSON_BYTES = 64 * 1024;

const [sdkEntry, steakRoot, dataDir, sessionId, parentModelId] = process.argv.slice(2);
const log = (...parts) => process.stderr.write(`[steak-antigravity-usap] ${parts.join(" ")}\n`);
console.log = (...parts) => log(...parts.map(String));
console.info = console.log;

const TOOL_NAMES = ["ultraterm_subagents", "ultraterm_hub"];
const PARENT_PROVIDER = "antigravity";
const PARENT_API = "steak-antigravity-parent";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PID_RE = /^\d+$/;
const ROUTING_PATH = path.join(process.env.HOME ?? "", ".config", "ultraterm", "routing.json");

function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}
function reply(id, result) {
  send({ jsonrpc: "2.0", id, result });
}
function fail(id, code, message) {
  send({ jsonrpc: "2.0", id, error: { code, message } });
}

// JSON-RPC error codes used over stdio.
export const PARSE_ERROR = -32700;
export const INVALID_REQUEST = -32600;
export const INTERNAL_ERROR = -32603;

// How long shutdown() waits for start() before exiting anyway.
export const SHUTDOWN_READY_TIMEOUT_MS = 3000;
const SHUTDOWN_TIMEOUT_MS = 5_000;
// How long Steak Pi's own stop goes first: short, because a closing MCP client may kill this
// process within half a second, and a worker nobody signalled then keeps editing.
const SHUTDOWN_SIGNAL_DELAY_MS = 150;
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** The process table, with start times so a reused pid is never signalled. */
function processTable() {
  let out;
  try { out = execFileSync("ps", ["-A", "-o", "pid=,ppid=,pgid=,lstart="], { encoding: "utf8", timeout: 2_000, maxBuffer: 16 * 1024 * 1024 }); }
  catch (error) { log(`could not list worker processes: ${error?.message ?? error}`); return []; }
  return out.split("\n").flatMap((line) => {
    const match = /^\s*(\d+)\s+(\d+)\s+(\d+)\s+(.+?)\s*$/.exec(line);
    return match ? [{ pid: Number(match[1]), ppid: Number(match[2]), pgid: Number(match[3]), started: match[4] }] : [];
  });
}

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch { return false; }
}

/** Signal everything below this process, now or when first seen (`seen` keeps those reparented since). */
function signalWorkers(seen, signal) {
  const table = processTable();
  const below = [process.pid];
  for (let index = 0; index < below.length; index += 1) {
    for (const row of table) {
      if (row.ppid !== below[index]) continue;
      below.push(row.pid);
      if (!seen.has(row.pid)) seen.set(row.pid, row);
    }
  }
  const started = new Map(table.map((row) => [row.pid, row.started]));
  for (const row of seen.values()) {
    // A detached worker leads its own group, which can outlive it.
    const targets = [...(row.pgid === row.pid ? [-row.pid] : []), ...(started.get(row.pid) === row.started ? [row.pid] : [])];
    for (const target of targets) {
      try { process.kill(target, signal); } catch { /* already gone */ }
    }
  }
}

/**
 * Stop the workers before this process ends. Steak Pi stops them in its `session_shutdown`
 * handlers (`dispose()` alone never runs those); whatever is still running below this process
 * afterwards, as with a Steak Pi that cannot stop its CLI workers, is signalled here.
 */
export async function stopWorkers(ready, { timeoutMs = SHUTDOWN_TIMEOUT_MS } = {}) {
  const deadline = Date.now() + timeoutMs;
  let settled = false;
  const stopped = settleWithin(ready, Math.min(SHUTDOWN_READY_TIMEOUT_MS, timeoutMs)).then(async (state) => {
    try { await state?.session?.extensionRunner?.emit?.({ type: "session_shutdown", reason: "quit" }); }
    finally { state?.session?.dispose?.(); }
  }).catch((error) => log(`worker shutdown: ${error?.message ?? error}`)).finally(() => { settled = true; });
  await Promise.race([stopped, delay(SHUTDOWN_SIGNAL_DELAY_MS)]);
  const seen = new Map();
  signalWorkers(seen, "SIGTERM");
  const running = () => [...seen.values()].some((row) => alive(row.pgid === row.pid ? -row.pid : row.pid));
  while (Date.now() < deadline && (!settled || running())) await delay(50);
  signalWorkers(seen, "SIGKILL");
}

/**
 * Whether this Steak Pi can launch a `claude-code/…` route picked from the worker chain: such a worker
 * runs on the in-process harness, whose own model runtime must carry the provider. Offering the route
 * to an older Steak Pi would turn a skipped chain head into a dispatch that fails outright.
 */
export function workersServeClaudeCode(steak) {
  try {
    return existsSync(path.join(steak, "extensions", "claude-code", "index.ts"))
      && readFileSync(path.join(steak, "src", "subagents", "pi-worker.ts"), "utf8").includes("createClaudeCodeProvider");
  } catch { return false; }
}


function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

// Classify one stdin line before touching it. A line is only ever dispatched as a
// JSON-RPC request when it parses to a plain object, so a `null`/number/string/array
// payload can never reach message destructuring or crash the process.
export function parseMessage(line) {
  if (typeof line !== "string" || !line.trim()) return { kind: "empty" };
  let value;
  try {
    value = JSON.parse(line);
  } catch {
    return { kind: "parse-error" };
  }
  if (!isPlainObject(value)) return { kind: "invalid-request" };
  return { kind: "request", message: value };
}

// Tracks the one-shot lifecycle of a tools/call reply: the MCP spec forbids a result
// for a cancelled request, and progress notifications sent after the final reply are
// meaningless to the client, so both are dropped here.
export function createReplyGuard() {
  let finished = false;
  const open = (signal) => !finished && !signal?.aborted;
  return {
    isFinished: () => finished,
    finish: () => {
      finished = true;
    },
    canReply: open,
    canUpdate: open,
  };
}

// Unique sibling temp path: a leftover from a crashed bridge whose pid was reused can
// never collide (and trip EEXIST under flag `wx`) with a later run's temp file.
export function tempSiblingPath(filePath) {
  return `${filePath}.${process.pid}.${Date.now()}.${randomBytes(6).toString("hex")}.tmp`;
}

// Resolve the ready promise, or null when start() has not settled inside the timeout.
export async function settleWithin(promise, timeoutMs = SHUTDOWN_READY_TIMEOUT_MS) {
  let timer;
  const timeout = new Promise((resolve) => {
    // Referenced on purpose: the caller awaits the race, and the timer is cleared once
    // it settles, so it never delays a healthy shutdown.
    timer = setTimeout(() => resolve(null), timeoutMs);
  });
  try {
    return await Promise.race([Promise.resolve(promise).then((value) => value, () => null), timeout]);
  } finally {
    clearTimeout(timer);
  }
}

export async function withOwnerDefault(args, routingPath = ROUTING_PATH) {
  if (!args || typeof args !== "object") return { args: {} };
  if (args.harness !== undefined || args.model !== undefined || args.profile !== undefined) {
    return { args };
  }
  let routing;
  try {
    routing = JSON.parse(await fs.readFile(routingPath, "utf8"));
  } catch {
    throw new Error(
      `No owner worker default (${routingPath} unreadable); pass model or profile explicitly — no default was guessed.`
    );
  }
  if (!routing || typeof routing !== "object" || Array.isArray(routing)) {
    throw new Error(
      `Owner routing config in ${routingPath} is invalid; pass model or profile explicitly.`
    );
  }
  const isReview = Array.isArray(args.tasks) && args.tasks.some((task) => task?.role === "reviewer");
  const selector = isReview ? routing.reviewerDefault ?? routing.workerDefault : routing.workerDefault;
  const hasChain =
    Array.isArray(routing.textWorkerChain) &&
    routing.textWorkerChain.some((entry) => typeof entry === "string" && entry.trim().length > 0);
  const validSelector =
    selector &&
    typeof selector === "object" &&
    !Array.isArray(selector) &&
    (typeof selector.profile === "string" && selector.profile.trim().length > 0) !==
      (typeof selector.model === "string" && selector.model.trim().length > 0);
  if (!validSelector && !hasChain) {
    throw new Error(
      `Owner ${isReview ? "reviewer" : "worker"} default in ${routingPath} is missing or invalid; pass model or profile explicitly.`
    );
  }
  // Leave model/profile unset so Steak Pi resolves the automatic worker chain,
  // taskClasses, free routes, quota spillover, and implicitReview natively
  // without turning an implicit dispatch into an override requiring routeReason.
  return { args };
}

// Antigravity hard-cancels any MCP tool call after ~3 minutes, so a foreground USAP wave
// or a long hub wait would be aborted mid-flight. `ultraterm_subagents` therefore runs in
// the background (an explicit `background: false` becomes a bounded wait), `ultraterm_hub
// wait` is capped well below the client timeout, and every tools/call replies within
// CALL_DEADLINE_MS.
export const MAX_HUB_WAIT_MS = 120_000;
export const USAP_WAIT_COMMAND = "steak-antigravity usap-wait <runId>";

// Hard per-call budget, measured from the moment the request arrives (cold start included).
// STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS may only shorten it (tests); it never exceeds this.
export const DEFAULT_CALL_DEADLINE_MS = 150_000;
const MIN_CALL_DEADLINE_MS = 100;

export function resolveCallDeadlineMs(env = process.env) {
  const raw = String(env?.STEAK_ANTIGRAVITY_USAP_CALL_DEADLINE_MS ?? "").trim();
  if (!raw) return DEFAULT_CALL_DEADLINE_MS;
  const value = Number(raw);
  if (!Number.isFinite(value) || value < MIN_CALL_DEADLINE_MS) return DEFAULT_CALL_DEADLINE_MS;
  return Math.min(DEFAULT_CALL_DEADLINE_MS, Math.floor(value));
}

// Time kept back from a wait so its own reply (and run view) still lands inside the budget.
export function deadlineMarginMs(totalMs) {
  return Math.min(10_000, Math.max(50, Math.floor(totalMs / 10)));
}

// ultraterm_hub wait: min(requested, MAX_HUB_WAIT_MS, remaining budget minus the margin).
export function hubWaitBudgetMs(requested, remainingMs, totalMs = DEFAULT_CALL_DEADLINE_MS) {
  const cap = Math.max(0, Math.min(MAX_HUB_WAIT_MS, Math.floor(remainingMs) - deadlineMarginMs(totalMs)));
  const asked = typeof requested === "number" && Number.isFinite(requested) ? Math.max(0, Math.floor(requested)) : cap;
  return Math.min(asked, cap);
}

export const ANTIGRAVITY_SUBAGENTS_GUIDANCE =
  "Antigravity: `background` defaults to true so this call returns at once and you can keep doing parallel work while workers run. " +
  "PreInvocation injects metadata-only `complete`/`stall`/`route_hop` pointers automatically on your next tool call. " +
  `When idle, run \`${USAP_WAIT_COMMAND}\` as an async shell command (WaitMsBeforeAsync=500) to wake up reactively instead of blocking on a foreground call; ` +
  "an explicit `background: false` dispatches in the background and waits at most about 2 minutes (Antigravity cancels MCP calls after 3), then returns the runId with the run still going.";

export const ANTIGRAVITY_HUB_GUIDANCE =
  `Antigravity: \`wait\` is capped at ${MAX_HUB_WAIT_MS / 1000}s (timeoutMs <= ${MAX_HUB_WAIT_MS}) to stay under the 3-minute MCP client timeout. ` +
  `Prefer non-blocking \`status\`, or run \`${USAP_WAIT_COMMAND}\` as an async shell command (WaitMsBeforeAsync=500) for reactive wakeup.`;

// Apply Antigravity-safe defaults to tools/call arguments. Explicit caller values win
// (except a hub wait longer than MAX_HUB_WAIT_MS, which is clamped). Never mutates input.
export function applyAntigravityDefaults(toolName, args) {
  const out = isPlainObject(args) ? { ...args } : {};
  if (toolName === "ultraterm_subagents") {
    if (out.background === undefined) out.background = true;
  } else if (toolName === "ultraterm_hub" && out.action === "wait") {
    const raw = out.timeoutMs;
    out.timeoutMs =
      typeof raw === "number" && Number.isFinite(raw)
        ? Math.min(MAX_HUB_WAIT_MS, Math.max(0, Math.floor(raw)))
        : MAX_HUB_WAIT_MS;
  }
  return out;
}

function appendDescription(existing, note) {
  const base = typeof existing === "string" ? existing.trim() : "";
  return base ? `${base} ${note}` : note;
}

function describe(definition) {
  const guidelines = (definition.promptGuidelines ?? []).map((line) => `- ${line}`).join("\n");
  const snippet = definition.promptSnippet ? `\n\n${definition.promptSnippet}` : "";
  return `${definition.description ?? ""}${snippet}${guidelines ? `\n\nGuidelines (Steak Pi USAP):\n${guidelines}` : ""}`;
}

// Build the MCP tools/list entry for one Steak Pi USAP tool, adapted for Antigravity:
// a deep-copied JSON schema (the source definition is never mutated) whose defaults and
// descriptions match applyAntigravityDefaults.
export function adaptToolForAntigravity(name, definition = {}) {
  const def = isPlainObject(definition) ? definition : {};
  const inputSchema = JSON.parse(JSON.stringify(isPlainObject(def.parameters) ? def.parameters : { type: "object" }));
  let description = describe(def);
  if (name === "ultraterm_subagents") {
    if (!isPlainObject(inputSchema.properties)) inputSchema.properties = {};
    const background = isPlainObject(inputSchema.properties.background)
      ? inputSchema.properties.background
      : { type: "boolean" };
    background.default = true;
    background.description = appendDescription(
      background.description,
      "Defaults to true in Antigravity (returns immediately; workers keep running)."
    );
    inputSchema.properties.background = background;
    description = `${ANTIGRAVITY_SUBAGENTS_GUIDANCE}\n\n${description}`;
  } else if (name === "ultraterm_hub") {
    const timeoutMs = isPlainObject(inputSchema.properties) ? inputSchema.properties.timeoutMs : undefined;
    if (isPlainObject(timeoutMs)) {
      timeoutMs.description = appendDescription(
        timeoutMs.description,
        `Antigravity caps wait at ${MAX_HUB_WAIT_MS} ms (also the default).`
      );
    }
    description = `${ANTIGRAVITY_HUB_GUIDANCE}\n\n${description}`;
  }
  return { name, description, inputSchema };
}

// One-line reminder appended to a background ultraterm_subagents start so the parent keeps
// working instead of blocking; empty when the call ran in the foreground or no safe run ID
// is known.
export function backgroundRunReminder(toolName, args, result) {
  if (toolName !== "ultraterm_subagents" || !isPlainObject(args) || args.background !== true) return "";
  const runId = extractRunId(result);
  if (!runId) return "";
  return (
    `Background USAP run ${runId}: keep working in parallel; PreInvocation surfaces complete/stall pointers. ` +
    `When idle, run \`steak-antigravity usap-wait ${runId}\` as an async shell command (WaitMsBeforeAsync=500).`
  );
}

// The safe run ID a dispatch reply names: details.run.runId/id or details.runId, else the
// extension's own "Started USAP run <id>" text. Empty when none is known.
export function extractRunId(result) {
  const details = isPlainObject(result?.details) ? result.details : {};
  const run = isPlainObject(details.run) ? details.run : {};
  const direct = [run.runId, run.id, details.runId].find((value) => typeof value === "string" && SAFE_RUN_ID_RE.test(value));
  if (direct) return direct;
  const text = (Array.isArray(result?.content) ? result.content : [])
    .map((part) => (part?.type === "text" && typeof part.text === "string" ? part.text : ""))
    .join("\n");
  const match = /Started USAP run ([A-Za-z0-9._:-]{1,64})(?![A-Za-z0-9._:-])/.exec(text);
  // Sentence punctuation after the ID ("Started USAP run r1.") is not part of it.
  const fromText = match?.[1].replace(/[.:]+$/, "");
  return fromText && SAFE_RUN_ID_RE.test(fromText) ? fromText : "";
}

// -- argument validation ---------------------------------------------------------------
// Pi's agent loop validates tool arguments against the tool schema before execute; the
// bridge does the same, so a malformed call gets a named, corrective error instead of a
// crash deep inside the extension. Everything here is read from the tool's own published
// schema at runtime (no hardcoded action lists).

const ACTION_HINTS = [
  [/^(?:abort|stop|kill|terminate|halt|end|cancell?ed)$/i, "cancel", "to stop a run use cancel"],
  [/^(?:result|results|get|show|info|check|poll|progress|output|state|read)$/i, "status", "to read a run's result use status"],
  [/^(?:ls|runs|all|index)$/i, "list", "to see runs use list"],
  [/^(?:message|msg|post|reply|notify)$/i, "send", "to message a worker use send"],
];

function schemaProperties(schema) {
  return isPlainObject(schema?.properties) ? schema.properties : {};
}

function schemaEnum(propertySchema) {
  if (!isPlainObject(propertySchema)) return null;
  if (Array.isArray(propertySchema.enum)) return propertySchema.enum.filter((value) => typeof value === "string");
  for (const key of ["anyOf", "oneOf"]) {
    if (!Array.isArray(propertySchema[key])) continue;
    const values = propertySchema[key]
      .map((entry) => (isPlainObject(entry) && typeof entry.const === "string" ? entry.const : null))
      .filter((value) => value !== null);
    if (values.length && values.length === propertySchema[key].length) return values;
  }
  return null;
}

function editDistance(a, b) {
  const left = a.toLowerCase();
  const right = b.toLowerCase();
  let previous = Array.from({ length: right.length + 1 }, (_, index) => index);
  for (let i = 1; i <= left.length; i += 1) {
    const current = [i];
    for (let j = 1; j <= right.length; j += 1) {
      current[j] = Math.min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (left[i - 1] === right[j - 1] ? 0 : 1));
    }
    previous = current;
  }
  return previous[right.length];
}

// The schema property an unknown argument most likely meant: a missing required property
// whose enum holds the unknown argument's value, else the nearest property name.
function suggestProperty(key, value, properties, missingRequired) {
  for (const name of missingRequired) {
    const values = schemaEnum(properties[name]);
    if (values && typeof value === "string" && values.includes(value)) return name;
  }
  let best = "";
  let bestDistance = Infinity;
  for (const name of Object.keys(properties)) {
    const distance = editDistance(key, name);
    if (distance < bestDistance) {
      best = name;
      bestDistance = distance;
    }
  }
  return best && bestDistance <= Math.max(2, Math.floor(key.length / 3)) ? best : "";
}

function quoted(value) {
  return JSON.stringify(typeof value === "string" ? plainText(value, 64) : value ?? null);
}

function notParameters(keys) {
  const shown = keys.slice(0, 6).map((key) => plainText(key, 40));
  return shown.length === 1 ? `${shown[0]} is not a parameter` : `${shown.join("/")} are not parameters`;
}

// Actions of ultraterm_hub that need no runId, read from the runId description the
// extension publishes ("Required for every action except list and routes."). Null when the
// schema states no such rule, in which case no runId requirement is enforced here.
function runIdOptionalActions(properties) {
  const description = isPlainObject(properties.runId) ? properties.runId.description : undefined;
  if (typeof description !== "string") return null;
  const match = /required for every action except ([a-z0-9_-]+(?:(?:,\s*|\s+and\s+|\s+or\s+|,\s*and\s+)[a-z0-9_-]+)*)/i.exec(description);
  if (!match) return null;
  return match[1].split(/,\s*and\s+|,\s*|\s+and\s+|\s+or\s+/i).map((item) => item.trim()).filter(Boolean);
}

function requiredSummary(required) {
  const names = required.map((name) => (name === "tasks" ? "tasks[1..N]" : name));
  return names.length <= 1 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`;
}

// Validate `args` for `toolName` against its published JSON schema. Returns
// { ok: true, args } (args possibly coerced by the SDK validator) or { ok: false, message }
// whose message starts with a named cause. `sdkValidate` is the loaded Pi SDK's
// validateToolArguments(tool, toolCall) when it exports one.
export function validateToolArguments(toolName, schema, args, sdkValidate = null) {
  if (!isPlainObject(args)) {
    return { ok: false, message: `InvalidArguments: ${toolName} arguments must be a JSON object (got ${Array.isArray(args) ? "an array" : typeof args}).` };
  }
  const properties = schemaProperties(schema);
  const known = Object.keys(properties);
  const required = Array.isArray(schema?.required) ? schema.required.filter((name) => typeof name === "string") : [];
  const closed = schema?.additionalProperties === false;
  const unknown = known.length || closed ? Object.keys(args).filter((key) => !Object.hasOwn(properties, key)) : [];
  const missing = required.filter((name) => args[name] === undefined);

  if (toolName === "ultraterm_subagents" && (required.includes("tasks") || Object.hasOwn(properties, "tasks"))) {
    const tasks = args.tasks;
    if (!Array.isArray(tasks) || tasks.length === 0) {
      const needs = requiredSummary(required.length ? required : ["tasks"]);
      const extra = unknown.length ? `; ${notParameters(unknown)}` : "";
      return { ok: false, message: `MissingTasks: ultraterm_subagents needs ${needs}${extra}` };
    }
  }

  if (toolName === "ultraterm_hub" && Object.hasOwn(properties, "action")) {
    const actions = schemaEnum(properties.action);
    if (args.action === undefined) {
      const guesses = unknown.map((key) => ({ key, to: suggestProperty(key, args[key], properties, missing) }));
      const guessed = guesses.find((entry) => entry.to === "action") ?? guesses[0];
      if (guessed?.to) return { ok: false, message: `UnknownArgument: ${quoted(guessed.key)} (did you mean ${guessed.to}?)` };
      const listed = actions ? ` (one of: ${actions.join(", ")})` : "";
      if (guessed) {
        return { ok: false, message: `UnknownArgument: ${quoted(guessed.key)} is not a parameter of ultraterm_hub; it needs action${listed}` };
      }
      return { ok: false, message: `MissingArgument: ultraterm_hub needs action${listed}` };
    }
    if (actions && !actions.includes(args.action)) {
      const hint = ACTION_HINTS.find(([rx, target]) => typeof args.action === "string" && rx.test(args.action) && actions.includes(target));
      return {
        ok: false,
        message: `InvalidHubAction: ${quoted(args.action)} is not an action; valid: ${actions.join(", ")}${hint ? `; ${hint[2]}` : ""}`,
      };
    }
    const optional = runIdOptionalActions(properties);
    if (optional && !optional.includes(args.action) && (args.runId === undefined || args.runId === "")) {
      const lister = actions?.includes("list") ? " (ultraterm_hub list shows run ids)" : "";
      return { ok: false, message: `MissingRunId: ${plainText(String(args.action), 40)} needs runId${lister}` };
    }
  }

  if (unknown.length && closed) {
    const key = unknown[0];
    const to = suggestProperty(key, args[key], properties, missing);
    return {
      ok: false,
      message: `UnknownArgument: ${quoted(key)}${to ? ` (did you mean ${to}?)` : ` is not a parameter of ${toolName}; valid: ${known.join(", ")}`}`,
    };
  }
  if (missing.length) {
    return { ok: false, message: `MissingArgument: ${toolName} needs ${missing.join(", ")}` };
  }
  for (const [key, value] of Object.entries(args)) {
    const propertySchema = properties[key];
    if (!isPlainObject(propertySchema) || value === undefined) continue;
    const values = schemaEnum(propertySchema);
    if (values && !values.includes(value)) {
      return { ok: false, message: `InvalidArgument: ${key} must be one of ${values.join(", ")} (got ${quoted(value)})` };
    }
  }

  if (typeof sdkValidate === "function" && isPlainObject(schema)) {
    try {
      const validated = sdkValidate({ name: toolName, description: "", parameters: schema }, { type: "toolCall", id: "steak-antigravity-validate", name: toolName, arguments: args });
      return { ok: true, args: isPlainObject(validated) ? validated : args };
    } catch (error) {
      const detail = plainText(String(error?.message ?? error).split("\n\nReceived arguments")[0], 600);
      return { ok: false, message: `InvalidArguments: ${detail}` };
    }
  }
  return { ok: true, args };
}

// -- stale bridge detection -------------------------------------------------------------

function readVersionFile(filePath) {
  try {
    const st = statSync(filePath);
    if (!st.isFile() || st.size > MAX_PLUGIN_JSON_BYTES) return null;
    const version = JSON.parse(readFileSync(filePath, "utf8"))?.version;
    return typeof version === "string" && version.trim() ? version.trim() : null;
  } catch {
    return null;
  }
}

export const RUNNING_PLUGIN_VERSION = readVersionFile(PLUGIN_JSON_PATH) ?? PLUGIN_VERSION;

function versionTuple(value) {
  const match = /^v?(\d+)\.(\d+)\.(\d+)$/.exec(String(value ?? "").trim());
  return match ? match.slice(1).map(Number) : null;
}

function compareVersions(left, right) {
  const a = versionTuple(left);
  const b = versionTuple(right);
  if (!a || !b) return 0;
  for (let index = 0; index < 3; index += 1) if (a[index] !== b[index]) return a[index] < b[index] ? -1 : 1;
  return 0;
}

// Cheap per-call probe of the installed plugin.json: stat every time, re-read only when the
// inode, size or mtime changed. Returns { version } or { version: null, error }.
export function createInstalledVersionProbe(filePath = PLUGIN_JSON_PATH) {
  let cache = null;
  return () => {
    let st;
    try {
      st = statSync(filePath);
    } catch (error) {
      return { version: null, error: `cannot stat ${filePath} (${error?.code ?? error?.message ?? error})` };
    }
    const key = `${st.ino}:${st.size}:${st.mtimeMs}`;
    if (cache?.key === key) return cache.result;
    const version = readVersionFile(filePath);
    const result = version ? { version } : { version: null, error: `${filePath} has no readable version` };
    cache = { key, result };
    return result;
  };
}

// One line for the tool result when this bridge's version differs from the installed one.
export function staleBridgeNote(runningVersion, installedVersion) {
  if (!runningVersion || !installedVersion || runningVersion === installedVersion) return "";
  const relation = compareVersions(installedVersion, runningVersion) > 0 ? "older than" : "different from";
  return (
    `StaleBridge: this pane's USAP bridge runs steak-antigravity ${runningVersion}, ${relation} the installed plugin ${installedVersion}; ` +
    "relaunching this agy pane loads the new bridge (nothing was restarted automatically)."
  );
}

// Per-bridge record read by `steak-antigravity doctor` to list bridges left running across
// an upgrade: <data>/usap-bridges/<bridgePid>.json, 0600 in 0700, removed on exit.
export const BRIDGE_STATE_DIR = "usap-bridges";

export function bridgeStatePath(baseDir, pid = process.pid) {
  return path.join(baseDir, BRIDGE_STATE_DIR, `${pid}.json`);
}

export function bridgeStateRecord({ pid = process.pid, parentPid = null, version = RUNNING_PLUGIN_VERSION, startedAt = Date.now(), pluginRoot } = {}) {
  return {
    bridgePid: pid,
    parentPid: PID_RE.test(String(parentPid ?? "")) ? Number(parentPid) : null,
    version,
    startedAt: Math.floor(startedAt / 1000),
    pluginRoot: pluginRoot ?? path.dirname(path.dirname(fileURLToPath(import.meta.url))),
  };
}

// -- route availability notice ----------------------------------------------------------
// Steak Pi injects a per-turn `USAP route availability: ...` line from its own
// before_agent_start hook. The bridge asks the hosted extension for that exact line through
// the stand-in session and publishes it for the PreInvocation hook.

export const ROUTE_NOTICE_DIR = "usap-route-notice";
export const ROUTE_NOTICE_MAX_BYTES = 2048;
export const ROUTE_NOTICE_REFRESH_MS = 5 * 60 * 1000;
export const ROUTE_NOTICE_PREFIX = "USAP route availability";
const ROUTE_PROBE_SENTINEL = "[steak-antigravity route availability probe]";

export function routeNoticePath(baseDir, parentPid) {
  return PID_RE.test(String(parentPid ?? "")) ? path.join(baseDir, ROUTE_NOTICE_DIR, `${parentPid}.json`) : null;
}

// Bound the notice to ROUTE_NOTICE_MAX_BYTES of UTF-8 with control characters flattened.
export function boundRouteNoticeText(text, maxBytes = ROUTE_NOTICE_MAX_BYTES) {
  if (typeof text !== "string") return "";
  const clean = text
    .replace(/[\u0000-\u001f\u007f-\u009f‪-‮⁦-⁩]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  if (Buffer.byteLength(clean, "utf8") <= maxBytes) return clean;
  let out = "";
  let bytes = 0;
  const budget = maxBytes - Buffer.byteLength("…", "utf8");
  for (const char of clean) {
    const size = Buffer.byteLength(char, "utf8");
    if (bytes + size > budget) break;
    out += char;
    bytes += size;
  }
  return `${out}…`;
}

// The availability paragraph the hook appended after the probe sentinel, or "".
export function extractRouteAvailabilityLine(systemPrompt, sentinel = ROUTE_PROBE_SENTINEL) {
  if (typeof systemPrompt !== "string") return "";
  const appended = systemPrompt.startsWith(sentinel) ? systemPrompt.slice(sentinel.length) : systemPrompt;
  const chunk = appended
    .split(/\n\s*\n/)
    .map((part) => part.trim())
    .find((part) => part.startsWith(ROUTE_NOTICE_PREFIX));
  return chunk ?? "";
}

// Run the hosted extension's own before_agent_start hooks through the stand-in session and
// return the availability line it injects ("" when it injects none). Throws a named error
// when the loaded Pi SDK offers no way to run the hook.
export async function probeRouteAvailability(session) {
  const runner = session?.extensionRunner;
  if (!runner || typeof runner.emitBeforeAgentStart !== "function") {
    throw new Error("RouteNoticeUnavailable: the loaded Pi SDK exposes no extensionRunner.emitBeforeAgentStart to run Steak Pi's route-availability hook");
  }
  const result = await runner.emitBeforeAgentStart("", undefined, { forceSystemPrompt: ROUTE_PROBE_SENTINEL });
  const prompt = result?.systemPromptOptions?.forceSystemPrompt;
  return extractRouteAvailabilityLine(typeof prompt === "string" ? prompt : "");
}

async function ensurePrivateDir(dir) {
  await fs.mkdir(dir, { recursive: true, mode: 0o700 });
  const st = await fs.lstat(dir);
  if (st.isSymbolicLink() || !st.isDirectory()) throw new Error(`UnsafeStateDir: ${dir} is not a real directory`);
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) {
    throw new Error(`UnsafeStateDir: ${dir} is not owned by this user`);
  }
  if ((st.mode & 0o077) !== 0) await fs.chmod(dir, 0o700);
}

// Atomically replace `filePath` with `body`: 0600 temp opened O_EXCL|O_NOFOLLOW in a 0700
// directory, then renamed over the target. Returns the inode now at `filePath`.
export async function writePrivateFileAtomic(filePath, body) {
  await ensurePrivateDir(path.dirname(filePath));
  const temporary = tempSiblingPath(filePath);
  const flags = fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | (fsConstants.O_NOFOLLOW ?? 0);
  const handle = await fs.open(temporary, flags, 0o600);
  try {
    await handle.writeFile(body);
  } finally {
    await handle.close();
  }
  try {
    await fs.rename(temporary, filePath);
  } catch (error) {
    await fs.unlink(temporary).catch(() => {});
    throw error;
  }
  return (await fs.lstat(filePath)).ino;
}

// Remove `filePath` only when it is still the file this process wrote (same inode), so a
// newer bridge for the same parent keeps its notice when an older one exits.
export function removeOwnedFileSync(filePath, ino) {
  if (!filePath) return false;
  try {
    const st = lstatSync(filePath);
    if (!st.isFile() || (ino !== undefined && ino !== null && st.ino !== ino)) return false;
    unlinkSync(filePath);
    return true;
  } catch {
    return false;
  }
}

// Serialised refresher: overlapping requests collapse into one follow-up run.
export function createRouteNoticeRefresher({ filePath, probe, logger = () => {}, now = () => Date.now() }) {
  let running = null;
  let again = false;
  let ino = null;
  let lastError = "";
  let closed = false;
  const once = async () => {
    if (closed) return;
    let text = "";
    try {
      text = boundRouteNoticeText(await probe());
    } catch (error) {
      const message = String(error?.message ?? error);
      const named = /^[A-Z][A-Za-z]+:/.test(message) ? message : `RouteNoticeUnavailable: ${message}`;
      if (named !== lastError) logger(named);
      lastError = named;
      text = "";
    }
    if (!text) {
      // Steak Pi injected no line (or could not compute it): never leave an old one behind.
      if (removeOwnedFileSync(filePath, ino)) ino = null;
      return;
    }
    try {
      ino = await writePrivateFileAtomic(filePath, `${JSON.stringify({ at: Math.floor(now() / 1000), text })}\n`);
      lastError = "";
      if (closed && removeOwnedFileSync(filePath, ino)) ino = null; // closed while writing
    } catch (error) {
      const message = `RouteNoticeWriteFailed: ${filePath}: ${error?.message ?? error}`;
      if (message !== lastError) logger(message);
      lastError = message;
    }
  };
  return {
    refresh() {
      if (!filePath || closed) return Promise.resolve();
      if (running) {
        again = true;
        return running;
      }
      running = (async () => {
        do {
          again = false;
          await once();
        } while (again);
      })().finally(() => {
        running = null;
      });
      return running;
    },
    cleanupSync() {
      closed = true;
      if (ino !== null) removeOwnedFileSync(filePath, ino);
      ino = null;
    },
    get ino() {
      return ino;
    },
  };
}

const TERMINAL_STATES = new Set(["done", "failed", "aborted", "cancelled", "timed_out", "interrupted"]);
const PROBLEM_STATES = new Set(["failed", "aborted", "cancelled", "timed_out", "interrupted"]);
const MAX_RUN_ROWS = 32;
const MAX_EVENT_COUNT = 10_000;
const MAX_SEEN_RUN_EVENTS = 256;
export const DEFAULT_STALL_THRESHOLD_MS = 5 * 60 * 1000;
export const USAP_EVENT_KINDS = new Set(["complete", "stall", "route_hop"]);
// Must match scripts/ui_transcript_sync.py _SAFE_RUN_ID_RE exactly.
export const SAFE_RUN_ID_RE = /^[A-Za-z0-9._:-]{1,64}$/;

function plainText(value, maxLen = 120) {
  if (typeof value !== "string") return "";
  const clean = value
    .replace(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  return clean.length > maxLen ? `${clean.slice(0, Math.max(1, maxLen - 1))}…` : clean;
}

function taskCount(value) {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.floor(value) : 0;
}

function boundedCount(value) {
  return Math.min(MAX_EVENT_COUNT, taskCount(value));
}

function stateKey(value) {
  return plainText(value).toLowerCase().replace(/\s+/g, "_") || "unknown";
}

function stateIcon(state) {
  return state === "done" ? "✓" : PROBLEM_STATES.has(state) ? "!" : state === "queued" ? "○" : "·";
}

function elapsed(startedAt, endedAt) {
  if (typeof startedAt !== "number" || !Number.isFinite(startedAt)) return "";
  const seconds = Math.max(0, Math.floor((taskCount(endedAt) - startedAt) / 1000));
  return seconds < 60
    ? `${seconds}s`
    : seconds < 3600
      ? `${Math.floor(seconds / 60)}m ${seconds % 60}s`
      : `${Math.floor(seconds / 3600)}h ${Math.floor(seconds / 60) % 60}m`;
}

function sanitizeRunIds(rawIds) {
  if (!Array.isArray(rawIds)) return [];
  const out = [];
  const seen = new Set();
  for (const item of rawIds) {
    if (typeof item !== "string" || !SAFE_RUN_ID_RE.test(item) || seen.has(item)) continue;
    seen.add(item);
    out.push(item);
    if (out.length >= 16) break;
  }
  return out;
}

function stringList(raw, maxItems = 4, maxLen = 40) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  for (const entry of raw) {
    const clean = plainText(entry, maxLen);
    if (clean) out.push(clean);
    if (out.length >= maxItems) break;
  }
  return out;
}

function normalizeHop(raw) {
  const clean = plainText(raw, 96);
  if (!clean) return "";
  return clean.replace(/\s*->\s*/g, " -> ");
}

function taskRouteHops(task) {
  const hops = [];
  if (Array.isArray(task.routeFallbacks)) {
    for (const entry of task.routeFallbacks.slice(-4)) {
      const hop = normalizeHop(entry);
      if (hop) hops.push(hop);
    }
  }
  if (task.reviewFallback && typeof task.reviewFallback === "object" && !Array.isArray(task.reviewFallback)) {
    const to = plainText(task.reviewFallback.to, 64);
    if (to && to !== "none") hops.push(`fallback -> ${to}`);
  }
  return hops;
}

function taskWorktreeBadge(task) {
  const wt = task.worktree && typeof task.worktree === "object" && !Array.isArray(task.worktree) ? task.worktree : null;
  const branch = plainText(wt?.branch ?? task.worktreeBranch, 48);
  const wtPath = plainText(wt?.path ?? wt?.worktreePath ?? task.worktreePath, 64);
  const dirty = wt?.dirty === true || task.worktreeDirty === true;
  if (!branch && !wtPath) return "";
  const base = branch && wtPath ? `${branch} (${wtPath})` : branch || wtPath;
  return `wt ${base}${dirty ? "*" : ""}`;
}

function taskDependencyBadge(task, key, stateByRef) {
  const explicitAwaiting = stringList(task.awaitingDependencies, 4, 36);
  const deps = stringList(task.dependsOn, 4, 36);
  if (key === "queued") {
    if (explicitAwaiting.length > 0) return `awaiting ${explicitAwaiting.join(", ")}`;
    if (deps.length > 0) {
      const pending = deps.filter((ref) => stateByRef.get(ref) !== "done");
      const shown = pending.length > 0 ? pending : deps;
      return `awaiting ${shown.join(", ")}`;
    }
    return "";
  }
  if (deps.length > 0) return `after ${deps.join(", ")}`;
  return "";
}

function runStalledSet(run) {
  const set = new Set();
  if (!Array.isArray(run?.stalledTasks)) return set;
  for (const item of run.stalledTasks) {
    if (typeof item === "string") {
      const clean = plainText(item, 80);
      if (clean) set.add(clean);
    } else if (item && typeof item === "object" && !Array.isArray(item)) {
      for (const field of [item.taskId, item.id, item.label]) {
        const clean = plainText(field, 80);
        if (clean) set.add(clean);
      }
    }
  }
  return set;
}

function taskStallState(task, key, observedAt, stalledSet, stallThresholdMs) {
  const active = !TERMINAL_STATES.has(key) && key !== "queued";
  if (!active) return { stalled: false, idleSpan: "" };
  const id = plainText(task.taskId ?? task.id, 80);
  const label = plainText(task.label, 80);
  const lastProgress =
    typeof task.lastProgressAt === "number" && Number.isFinite(task.lastProgressAt) ? task.lastProgressAt : null;
  const idleMs = lastProgress !== null ? Math.max(0, observedAt - lastProgress) : 0;
  const explicit = task.stalled === true || (id && stalledSet.has(id)) || (label && stalledSet.has(label));
  const timedIdle = stallThresholdMs > 0 && lastProgress !== null && idleMs >= stallThresholdMs;
  if (!explicit && !timedIdle) return { stalled: false, idleSpan: "" };
  const idleSpan =
    typeof task.stalledAfterMs === "number" && Number.isFinite(task.stalledAfterMs) && task.stalledAfterMs > 0
      ? elapsed(0, task.stalledAfterMs)
      : lastProgress !== null && idleMs > 0
        ? elapsed(lastProgress, observedAt)
        : "";
  return { stalled: true, idleSpan };
}

function runTaskStats(run, observedAt, stallThresholdMs) {
  const tasks = (Array.isArray(run?.tasks) ? run.tasks : []).filter(
    (task) => task && typeof task === "object" && !Array.isArray(task)
  );
  const keys = tasks.map((task) => stateKey(task.state));
  const stalledSet = runStalledSet(run);
  let doneCount = 0;
  let failedCount = 0;
  let queuedCount = 0;
  let workingCount = 0;
  let hopCount = 0;
  let worktreeCount = 0;
  let stalledCount = 0;
  const stateByRef = new Map();
  tasks.forEach((task, index) => {
    const k = keys[index];
    const tid = plainText(task.taskId ?? task.id, 80);
    const lbl = plainText(task.label, 80);
    if (tid) stateByRef.set(tid, k);
    if (lbl) stateByRef.set(lbl, k);
    if (k === "done") doneCount += 1;
    else if (PROBLEM_STATES.has(k)) failedCount += 1;
    else if (k === "queued") queuedCount += 1;
    else workingCount += 1;
  });
  const meta = tasks.map((task, index) => {
    const k = keys[index];
    const hops = taskRouteHops(task);
    const worktree = taskWorktreeBadge(task);
    const dep = taskDependencyBadge(task, k, stateByRef);
    const stall = taskStallState(task, k, observedAt, stalledSet, stallThresholdMs);
    hopCount += hops.length;
    if (worktree) worktreeCount += 1;
    if (stall.stalled) stalledCount += 1;
    return { key: k, hops, worktree, dep, stall };
  });
  return {
    tasks,
    meta,
    taskCount: tasks.length,
    doneCount,
    failedCount,
    queuedCount,
    workingCount,
    hopCount,
    worktreeCount,
    stalledCount,
  };
}

// Build a strictly metadata-only pointer record for usap-events/<pid>.jsonl.
// Never carries worker output, labels, errors, prompts, or free-form strings.
export function buildUsapEventRecord(kind, input = {}, at = Date.now()) {
  const safeKind = USAP_EVENT_KINDS.has(kind) ? kind : "complete";
  const runs = Array.isArray(input.runs)
    ? input.runs.filter((r) => r && typeof r === "object" && !Array.isArray(r))
    : input.run && typeof input.run === "object" && !Array.isArray(input.run)
      ? [input.run]
      : [];
  const collectedIds = [...(Array.isArray(input.runIds) ? input.runIds : [])];
  for (const run of runs) {
    const rid = run.runId ?? run.id;
    if (typeof rid === "string") collectedIds.push(rid);
  }
  const runIds = sanitizeRunIds(collectedIds);
  let taskCountVal = input.taskCount;
  let doneCountVal = input.doneCount;
  let failedCountVal = input.failedCount;
  if (runs.length > 0 && taskCountVal === undefined && doneCountVal === undefined && failedCountVal === undefined) {
    taskCountVal = 0;
    doneCountVal = 0;
    failedCountVal = 0;
    for (const run of runs) {
      const stats = runTaskStats(run, taskCount(at), 0);
      taskCountVal += stats.taskCount;
      doneCountVal += stats.doneCount;
      failedCountVal += stats.failedCount;
    }
  }
  return {
    kind: safeKind,
    runIds,
    taskCount: boundedCount(taskCountVal),
    doneCount: boundedCount(doneCountVal),
    failedCount: boundedCount(failedCountVal),
    at: taskCount(at),
  };
}

// Detect newly surfaced deterministic stall or route_hop events for a run without duplicates.
export function detectRunEventNotices(run, seenByRun = new Map(), now = Date.now(), options = {}) {
  if (!run || typeof run !== "object" || Array.isArray(run)) return [];
  const rawRunId = run.runId ?? run.id;
  if (typeof rawRunId !== "string" || !SAFE_RUN_ID_RE.test(rawRunId)) return [];
  const stallThresholdMs =
    typeof options.stallThresholdMs === "number" && Number.isFinite(options.stallThresholdMs) && options.stallThresholdMs >= 0
      ? options.stallThresholdMs
      : DEFAULT_STALL_THRESHOLD_MS;
  const observedAt =
    typeof run.observedAt === "number" && Number.isFinite(run.observedAt) ? run.observedAt : taskCount(now);
  const stats = runTaskStats(run, observedAt, stallThresholdMs);
  const prev = seenByRun.get(rawRunId) ?? { hops: 0, stalled: 0 };
  const notices = [];
  if (stats.hopCount > prev.hops) {
    notices.push(
      buildUsapEventRecord(
        "route_hop",
        {
          runIds: [rawRunId],
          taskCount: stats.taskCount,
          doneCount: stats.doneCount,
          failedCount: stats.failedCount,
        },
        now
      )
    );
  }
  if (stats.stalledCount > prev.stalled) {
    notices.push(
      buildUsapEventRecord(
        "stall",
        {
          runIds: [rawRunId],
          taskCount: stats.taskCount,
          doneCount: stats.doneCount,
          failedCount: stats.failedCount,
        },
        now
      )
    );
  }
  if (seenByRun.has(rawRunId)) {
    // Refresh recency (LRU) so active long-running runs are not evicted ahead of idle ones.
    seenByRun.delete(rawRunId);
  } else if (seenByRun.size >= MAX_SEEN_RUN_EVENTS) {
    const oldestKey = seenByRun.keys().next().value;
    if (oldestKey !== undefined) seenByRun.delete(oldestKey);
  }
  seenByRun.set(rawRunId, {
    hops: Math.max(prev.hops, stats.hopCount),
    stalled: stats.stalledCount,
  });
  return notices;
}

export function formatRunView(run, now = Date.now(), options = {}) {
  if (!run || typeof run !== "object" || Array.isArray(run)) return null;
  const stallThresholdMs =
    typeof options.stallThresholdMs === "number" && Number.isFinite(options.stallThresholdMs) && options.stallThresholdMs >= 0
      ? options.stallThresholdMs
      : DEFAULT_STALL_THRESHOLD_MS;
  const observedAt =
    typeof run.observedAt === "number" && Number.isFinite(run.observedAt) ? run.observedAt : taskCount(now);
  const stats = runTaskStats(run, observedAt, stallThresholdMs);
  const total = stats.taskCount;
  const parts = [`${stats.doneCount} done`];
  if (stats.failedCount) parts.push(`${stats.failedCount} failed`);
  if (stats.workingCount || stats.queuedCount) parts.push(`${stats.workingCount} working`, `${stats.queuedCount} queued`);
  if (stats.stalledCount) parts.push(`${stats.stalledCount} stalled`);
  if (stats.hopCount) parts.push(`${stats.hopCount} ${stats.hopCount === 1 ? "route hop" : "route hops"}`);
  if (stats.worktreeCount) parts.push(`${stats.worktreeCount} ${stats.worktreeCount === 1 ? "worktree" : "worktrees"}`);
  const runId = plainText(run.runId ?? run.id);
  const route =
    run.selection && typeof run.selection === "object" && !Array.isArray(run.selection)
      ? plainText(run.selection.route)
      : "";
  const routeSuffix = route ? ` · ${route}` : "";
  const rows = [
    `${stateIcon(stateKey(run.state))} Subagents · ${parts.join(" · ")} · ${total - stats.workingCount - stats.queuedCount}/${total}${runId ? ` · ${runId}` : ""}`,
  ];
  stats.tasks.slice(0, MAX_RUN_ROWS).forEach((task, index) => {
    const info = stats.meta[index];
    const ended = typeof task.endedAt === "number" && Number.isFinite(task.endedAt) ? task.endedAt : observedAt;
    const span = elapsed(task.startedAt, ended);
    const label = plainText(task.label) || plainText(task.taskId) || plainText(task.task) || "Unnamed task";
    const extras = [];
    if (info.dep) extras.push(info.dep);
    if (info.hops.length > 0) extras.push(`hop ${info.hops.slice(-2).join(", ")}`);
    else if (routeSuffix) extras.push(route);
    if (info.worktree) extras.push(info.worktree);
    if (info.stall.stalled) extras.push(info.stall.idleSpan ? `STALLED (${info.stall.idleSpan} idle)` : "STALLED");
    const extraSuffix = extras.length > 0 ? ` · ${extras.join(" · ")}` : "";
    rows.push(`${stateIcon(info.key)} ${label}  ${info.key.replace(/_/g, " ")}${span ? ` · ${span}` : ""}${extraSuffix}`);
  });
  if (stats.tasks.length > MAX_RUN_ROWS) {
    rows.push(`… +${stats.tasks.length - MAX_RUN_ROWS} more · hub status for details`);
  }
  return rows.join("\n");
}

export function withRunView(view, content) {
  const blocks = content
    .map((part) => (typeof part?.text === "string" ? { type: "text", text: part.text } : null))
    .filter(Boolean);
  if (!blocks.length) return [{ type: "text", text: view }];
  return [{ type: "text", text: `${view}\n\n${blocks[0].text}` }, ...blocks.slice(1)];
}

export async function isRegularOwnedFile(filePath) {
  try {
    const st = await fs.lstat(filePath);
    if (!st.isFile() || st.isSymbolicLink()) return false;
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) return false;
    return true;
  } catch {
    return false;
  }
}

function pidIsAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === "EPERM";
  }
}

// `${parentPid}.json.${pid}.tmp` (legacy) and `${parentPid}.json.${pid}.${time}.${rand}.tmp`.
const BY_PID_TMP_RE = /^(\d+)\.json\.[\w.-]+\.tmp$/;
// `${sessionId}.json.${pid}.tmp` / `${sessionId}.json.${pid}.${time}.${rand}.tmp` sharing the
// `usap/` directory with the session map files.
const USAP_TMP_RE = /^[\w-]+\.json\.[\w.-]+\.tmp$/;
const EVENT_FILE_RE = /^(\d+)\.(?:jsonl|cursor\.json|cursor\.lock)$/;
const TEMP_FILE_MAX_AGE_MS = 60 * 60 * 1000;

export async function sweepStaleBridgeFiles(baseDir, nowMs = Date.now(), maxAgeMs = 24 * 60 * 60 * 1000) {
  const dirs = [
    { dir: path.join(baseDir, "usap"), mode: "usap" },
    { dir: path.join(baseDir, "usap", "by-pid"), mode: "by-pid" },
    { dir: path.join(baseDir, "usap-events"), mode: "events" },
    // Per-bridge version records (<bridgePid>.json) and route notices (<parentPid>.json):
    // dropped as soon as their PID is gone, temps after an hour.
    { dir: path.join(baseDir, BRIDGE_STATE_DIR), mode: "by-pid" },
    { dir: path.join(baseDir, ROUTE_NOTICE_DIR), mode: "by-pid" },
  ];
  let removed = 0;
  for (const { dir, mode } of dirs) {
    let entries;
    try {
      entries = await fs.readdir(dir);
    } catch {
      continue;
    }
    for (const name of entries) {
      let pid = null;
      if (mode === "usap") {
        if (!USAP_TMP_RE.test(name)) continue;
      } else if (mode === "by-pid") {
        if (name.endsWith(".json")) {
          const stem = name.slice(0, -".json".length);
          if (!PID_RE.test(stem)) continue;
          pid = Number(stem);
        } else {
          const match = BY_PID_TMP_RE.exec(name);
          if (!match) continue;
          pid = Number(match[1]);
        }
      } else {
        const match = EVENT_FILE_RE.exec(name);
        if (!match) continue;
        pid = Number(match[1]);
      }
      const pidDead = pid !== null && !pidIsAlive(pid);
      const full = path.join(dir, name);
      try {
        const st = await fs.lstat(full);
        if (st.isSymbolicLink() || !st.isFile()) continue;
        const stale = nowMs - st.mtimeMs >= (mode === "events" ? maxAgeMs : TEMP_FILE_MAX_AGE_MS);
        let drop;
        if (mode === "events") drop = pidDead && stale;
        else if (mode === "usap") drop = stale;
        else drop = pidDead || (stale && name.endsWith(".tmp"));
        if (!drop) continue;
        await fs.unlink(full);
        removed += 1;
      } catch {
        // Ignore concurrent cleanup.
      }
    }
  }
  return removed;
}

export function resolveBridgeCwd(env = process.env, fallback = process.cwd()) {
  const raw = (env.STEAK_ANTIGRAVITY_WORKSPACE_CWD || env.ULTRATERM_WORKSPACE_CWD || "").trim();
  if (raw && path.isAbsolute(raw)) {
    try {
      const resolved = realpathSync(raw);
      if (statSync(resolved).isDirectory()) return resolved;
    } catch {
      // Fall through to fallback.
    }
  }
  return fallback;
}

const HUB_ACTIONS_REQUIRING_HOST_SESSION = new Set(["resume", "cancel", "send", "redirect", "record-outcome"]);

export function requiresHostSessionMaterialization(toolName, args) {
  if (toolName === "ultraterm_subagents") return true;
  if (toolName === "ultraterm_hub") {
    const action = isPlainObject(args) && typeof args.action === "string" ? args.action : "";
    return HUB_ACTIONS_REQUIRING_HOST_SESSION.has(action);
  }
  return false;
}

export async function writeHostSessionRecords({ dataDir: rootDir, mapFile, sessionId: sid, sessionFile, parentPid = "", writeMap = true }) {
  const now = Date.now();
  if (writeMap && mapFile) {
    await writePrivateFileAtomic(mapFile, JSON.stringify({ sessionId: sid, sessionFile, createdAt: now }));
  }
  if (PID_RE.test(parentPid)) {
    const target = path.join(rootDir, "usap", "by-pid", `${parentPid}.json`);
    await writePrivateFileAtomic(
      target,
      JSON.stringify({ parentPid: Number(parentPid), bridgePid: process.pid, sessionId: sid, sessionFile, createdAt: now })
    );
  }
}

export async function materializeSessionManagerFile(manager, sessionFile) {
  const header = typeof manager?.getHeader === "function" ? manager.getHeader() : null;
  const entries = typeof manager?.getEntries === "function" ? manager.getEntries() : [];
  const records = [];
  if (header && typeof header === "object") records.push(header);
  if (Array.isArray(entries)) {
    for (const entry of entries) {
      if (entry && typeof entry === "object") records.push(entry);
    }
  }
  const payload = records.length > 0 ? `${records.map((entry) => JSON.stringify(entry)).join("\n")}\n` : "";
  await fs.mkdir(path.dirname(sessionFile), { recursive: true, mode: 0o700 });
  try {
    await fs.writeFile(sessionFile, payload, { flag: "wx", mode: 0o600 });
  } catch (error) {
    if (error?.code !== "EEXIST") throw error;
  }
  if (typeof manager?.setSessionFile === "function") {
    manager.setSessionFile(sessionFile);
  }
}

export function createHostSessionMaterializer({
  manager,
  mapFile,
  sessionId: sid,
  dataDir: rootDir,
  parentPid = "",
  existing = false,
  logger = log,
}) {
  let materialized = Boolean(existing);
  let inflightPromise = null;
  const currentSessionFile = () => manager?.getSessionFile?.() ?? null;

  return {
    isMaterialized: () => materialized,
    ensure: async () => {
      if (materialized) return currentSessionFile();
      if (inflightPromise) return inflightPromise;
      const file = currentSessionFile();
      if (!file) {
        materialized = true;
        return null;
      }
      inflightPromise = (async () => {
        await materializeSessionManagerFile(manager, file);
        const persistedFile = manager?.getSessionFile?.() || file;
        await writeHostSessionRecords({
          dataDir: rootDir,
          mapFile,
          sessionId: sid,
          sessionFile: persistedFile,
          parentPid,
          writeMap: true,
        });
        materialized = true;
        logger(`materialized host session ${persistedFile}`);
        return persistedFile;
      })();
      try {
        return await inflightPromise;
      } finally {
        inflightPromise = null;
      }
    },
  };
}

async function sessionFileFor(sdk, cwd, agentDir) {
  const mapDir = path.join(dataDir, "usap");
  const mapFile = path.join(mapDir, `${sessionId}.json`);
  const rawSessionsRoot = path.resolve(path.join(agentDir, "sessions"));
  let sessionsRoot = rawSessionsRoot;
  try {
    sessionsRoot = realpathSync(rawSessionsRoot);
  } catch {
    // Sessions directory may not exist yet.
  }
  try {
    const saved = JSON.parse(await fs.readFile(mapFile, "utf8"));
    if (
      saved?.sessionId === sessionId &&
      typeof saved.sessionFile === "string" &&
      path.isAbsolute(saved.sessionFile) &&
      (await isRegularOwnedFile(saved.sessionFile))
    ) {
      const real = realpathSync(saved.sessionFile);
      const rel = path.relative(sessionsRoot, real);
      if (rel && !rel.startsWith("..") && !path.isAbsolute(rel)) {
        return { manager: sdk.SessionManager.open(real), mapFile, existing: true };
      }
      log(`ignored out-of-root sessionFile in ${mapFile}: ${real}`);
    }
  } catch {
    // First bridge start for this session id.
  }
  const manager = sdk.SessionManager.create(cwd);
  const allocated = manager.getSessionFile?.();
  if (typeof allocated !== "string" || !allocated) {
    throw new Error("Pi did not allocate a USAP host session file");
  }
  return { manager, mapFile, existing: false };
}

async function start() {
  if (!UUID_RE.test(sessionId ?? "")) {
    throw new Error(`Session id is missing or not a UUID (got ${JSON.stringify(sessionId ?? null)})`);
  }
  void sweepStaleBridgeFiles(dataDir).catch(() => {});
  const sdk = await import(pathToFileURL(sdkEntry).href);
  const cwd = resolveBridgeCwd();
  const agentDir = sdk.getAgentDir();
  const modelId = parentModelId || "antigravity";

  const standIn = (pi) => {
    pi.registerProvider(PARENT_PROVIDER, {
      name: "Antigravity (Steak Antigravity USAP parent)",
      baseUrl: "https://antigravity-parent.invalid",
      apiKey: "antigravity-parent-never-sends",
      api: PARENT_API,
      streamSimple() {
        throw new Error("The Antigravity USAP parent is a stand-in; it never runs inference through Pi.");
      },
      models: [
        {
          id: modelId,
          name: `Antigravity ${modelId}`.trim(),
          input: ["text", "image"],
          reasoning: true,
          contextWindow: 200000,
          maxTokens: 64000,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        },
      ],
    });
  };

  const additionalExtensionPaths = [path.join(steakRoot, "extensions", "ultraterm-subagents.ts")];
  const agyExtensionPath = path.join(steakRoot, "extensions", "agy", "index.ts");
  try {
    if (statSync(agyExtensionPath).isFile()) {
      additionalExtensionPaths.push(agyExtensionPath);
    }
  } catch {
    // Older Steak Pi versions without extensions/agy still host USAP cleanly.
  }

  // The operator's claude-code routes, registered by Steak Pi's own provider extension.
  if (workersServeClaudeCode(steakRoot)) additionalExtensionPaths.push(path.join(steakRoot, "extensions", "claude-code", "index.ts"));
  else log("this Steak Pi cannot launch a claude-code route for a worker with no named model, so such a worker skips it; update Steak Pi");

  const resourceLoader = new sdk.DefaultResourceLoader({
    cwd,
    agentDir,
    noExtensions: true,
    noSkills: true,
    noPromptTemplates: true,
    noThemes: true,
    noContextFiles: true,
    additionalExtensionPaths,
    extensionFactories: [standIn],
  });
  await resourceLoader.reload();
  const { manager, mapFile, existing } = await sessionFileFor(sdk, cwd, agentDir);
  const { session } = await sdk.createAgentSession({ cwd, agentDir, resourceLoader, sessionManager: manager });
  const registry = session.modelRegistry ?? session.extensionRunner?.createContext?.().modelRegistry;
  if (typeof registry?.refresh === "function") {
    try {
      await registry.refresh();
    } catch (error) {
      log(`non-fatal modelRegistry refresh warning: ${error?.message ?? error}`);
    }
  }
  const parent = registry?.find?.(PARENT_PROVIDER, modelId);
  if (!parent) throw new Error("Could not register Antigravity parent identity with Pi");
  await session.setModel(parent);

  const file = manager.getSessionFile?.() ?? null;
  const parentPid = process.env.STEAK_ANTIGRAVITY_PARENT_PID ?? "";
  const hostSessionMaterializer = createHostSessionMaterializer({
    manager,
    mapFile,
    sessionId,
    dataDir,
    parentPid,
    existing,
  });
  if (file && existing) {
    await writeHostSessionRecords({
      dataDir,
      mapFile,
      sessionId,
      sessionFile: file,
      parentPid,
      writeMap: false,
    });
  }

  let eventsPath = null;
  if (file && PID_RE.test(parentPid)) {
    eventsPath = path.join(dataDir, "usap-events", `${parentPid}.jsonl`);
    session.subscribe((event) => {
      const message = event?.message;
      if (event?.type !== "message_end" || message?.customType !== "ultraterm-subagents-complete") return;
      const details = message.details && typeof message.details === "object" ? message.details : {};
      const record = buildUsapEventRecord(
        "complete",
        {
          runIds: details.runIds,
          run: details.run,
          runs: details.runs,
          taskCount: details.taskCount,
          doneCount: details.doneCount,
          failedCount: details.failedCount,
        },
        Date.now()
      );
      appendUsapEvents(eventsPath, [record]);
    });
  }

  const tools = TOOL_NAMES.map((name) => ({ name, definition: session.getToolDefinition(name) }));
  const missing = tools.filter((tool) => !tool.definition).map((tool) => tool.name);
  if (missing.length) throw new Error(`Steak Pi did not register ${missing.join(", ")}`);
  // Pi's own tool-argument validator when the loaded SDK entry exports one; otherwise the
  // bridge's local schema checks stand alone.
  const sdkValidate = typeof sdk.validateToolArguments === "function" ? sdk.validateToolArguments : null;
  return {
    session,
    tools,
    hostSession: file,
    eventsPath,
    sdkValidate,
    ensureHostSession: hostSessionMaterializer.ensure,
    isHostSessionMaterialized: hostSessionMaterializer.isMaterialized,
  };
}

let ready;
const inflight = new Map();
const seenRunEvents = new Map();
const CALL_DEADLINE_MS = resolveCallDeadlineMs();
const DEADLINE = Symbol("usap-call-deadline");
const installedVersion = createInstalledVersionProbe();
let installedVersionError = "";
let routeNotice = null;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// Resolve with the promise's value, or DEADLINE once `deadlineAt` passes. The timer is
// cleared as soon as either side settles.
function raceDeadline(promise, deadlineAt) {
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => resolve(DEADLINE), Math.max(0, deadlineAt - Date.now()));
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function textResult(text, isError) {
  return { isError, content: [{ type: "text", text }] };
}

// Append the StaleBridge line when the plugin on disk no longer matches this bridge.
function withStaleBridgeNote(result) {
  const probe = installedVersion();
  if (!probe.version) {
    if (probe.error && probe.error !== installedVersionError) log(`StaleBridgeCheckFailed: ${probe.error}`);
    installedVersionError = probe.error ?? "";
    return result;
  }
  installedVersionError = "";
  const note = staleBridgeNote(RUNNING_PLUGIN_VERSION, probe.version);
  if (!note || !Array.isArray(result?.content)) return result;
  return { ...result, content: [...result.content, { type: "text", text: note }] };
}

function recordRunEvents(state, run) {
  if (!state?.eventsPath || !isPlainObject(run)) return;
  appendUsapEvents(state.eventsPath, detectRunEventNotices(run, seenRunEvents));
}

function presentResult(toolName, args, result) {
  const content = textParts(result);
  let presented = content;
  const run = result?.details?.run;
  if (isPlainObject(run) && (run.runId || run.id || Array.isArray(run.tasks))) {
    const view = formatRunView(run);
    if (view) presented = withRunView(view, content);
  }
  const reminder = backgroundRunReminder(toolName, args, result);
  if (reminder) presented = [...presented, { type: "text", text: reminder }];
  // A refused or failed dispatch is a result that says so, not a throw: pass its own verdict on.
  return { content: presented, isError: result?.isError === true };
}

function seconds(ms) {
  return Math.max(1, Math.round(ms / 1000));
}

// The reply sent when a call reaches CALL_DEADLINE_MS. Never cancels anything.
function deadlineReply(phase) {
  const budget = seconds(CALL_DEADLINE_MS);
  if (phase.stage === "starting" || phase.stage === "validating") {
    return textResult(
      `UsapCallDeadline: the USAP bridge was still starting (loading Pi and Steak Pi) when this call reached its ${budget}s budget; nothing was dispatched. ` +
        "Retry the call; if this repeats, run `steak-antigravity doctor`.",
      true
    );
  }
  if (phase.tool === "ultraterm_subagents" && phase.runId) {
    return textResult(stillRunningText(phase.runId, phase.waitedMs ?? 0, 0), false);
  }
  if (phase.tool === "ultraterm_subagents") {
    return textResult(
      `UsapCallDeadline: ultraterm_subagents is still launching after ${budget}s (the launch phase can block while routes fall through to the next tier); ` +
        "the dispatch was not cancelled and keeps going. Do not dispatch it again: `ultraterm_hub list` will show the run once it starts, " +
        "and PreInvocation surfaces its completion.",
      false
    );
  }
  const action = phase.action ? ` ${plainText(String(phase.action), 40)}` : "";
  return textResult(
    `UsapCallDeadline: ultraterm_hub${action} did not return within ${budget}s; it was not cancelled and may still take effect. ` +
      "Check `ultraterm_hub status` (or `list`) before retrying.",
    true
  );
}

function stillRunningText(runId, waitedMs, peerMessages) {
  const peers = peerMessages > 0 ? ` ${peerMessages} peer message(s) arrived meanwhile; read them with \`ultraterm_hub inbox\`.` : "";
  return (
    `USAP run ${runId} is still running after a bounded ${seconds(waitedMs)}s foreground wait (Antigravity cancels MCP tool calls after 3 minutes, ` +
    `so background: false waits at most ${seconds(Math.min(MAX_HUB_WAIT_MS, CALL_DEADLINE_MS))}s). It was not cancelled. ` +
    `Follow it with \`ultraterm_hub status\` (runId ${runId}) or run \`steak-antigravity usap-wait ${runId}\` as an async shell command (WaitMsBeforeAsync=500); ` +
    `PreInvocation surfaces its completion.${peers}`
  );
}

// background: false, honoured as a bounded wait: the run was dispatched in the background;
// wait for it through the extension's own `ultraterm_hub wait` until the budget runs out.
async function boundedForegroundWait({ id, state, runId, dispatchResult, dispatchArgs, context, deadlineAt, phase, signal }) {
  // A refused dispatch started nothing: no run to wait for.
  if (dispatchResult?.isError === true) return presentResult("ultraterm_subagents", dispatchArgs, dispatchResult);
  const hub = state.tools.find((entry) => entry.name === "ultraterm_hub");
  if (!runId || !hub) {
    const presented = presentResult("ultraterm_subagents", dispatchArgs, dispatchResult);
    const why = !runId ? "the dispatch reply named no run id" : "ultraterm_hub is not registered";
    presented.content.push({
      type: "text",
      text: `background: false could not wait here (${why}); the run continues in the background. \`ultraterm_hub list\` shows it.`,
    });
    return presented;
  }
  phase.stage = "waiting";
  const hubProps = schemaProperties(hub.definition?.parameters);
  const waitModes = schemaEnum(hubProps.mode);
  const startedWait = Date.now();
  let waited = null;
  let peerMessages = 0;
  for (let round = 0; round < 64; round += 1) {
    const budget = hubWaitBudgetMs(undefined, deadlineAt - Date.now(), CALL_DEADLINE_MS);
    if (budget < 100 || signal.aborted) break;
    const roundStart = Date.now();
    const waitArgs = { action: "wait", runId, timeoutMs: budget, ...(waitModes?.includes("all") ? { mode: "all" } : {}) };
    const result = await hub.definition.execute(`agy-${id}-wait-${round}`, waitArgs, signal, () => {}, context);
    phase.waitedMs = Date.now() - startedWait;
    const run = result?.details?.run;
    recordRunEvents(state, run);
    const runState = isPlainObject(run) && typeof run.state === "string" ? run.state : "";
    if (runState && runState !== "running") {
      waited = result;
      break;
    }
    const text = textParts(result).map((part) => part.text).join("\n");
    if (/^Peer message/.test(text)) peerMessages += 1;
    else if (runState !== "running") break; // no run state to go on: stop rather than spin
    if (Date.now() - roundStart < 200) await sleep(200);
  }
  if (waited) return presentResult("ultraterm_subagents", { ...dispatchArgs, background: false }, waited);
  const presented = presentResult("ultraterm_subagents", { ...dispatchArgs, background: false }, dispatchResult);
  presented.content.push({ type: "text", text: stillRunningText(runId, Date.now() - startedWait, peerMessages) });
  return presented;
}

// Everything a tools/call does after it arrives. Returns the MCP result, a JSON-RPC error
// ({ jsonRpcError }), or null when nothing may be sent (cancelled or past the deadline).
async function runToolsCall(id, params, { controller, guard, phase, deadlineAt }) {
  let state;
  try {
    state = await ready;
  } catch (error) {
    return textResult(`USAP is unavailable from Antigravity: ${error?.message ?? error}. Work directly and say so.`, true);
  }
  // Past the deadline (or cancelled) the caller was already answered: never dispatch late.
  if (!guard.canReply(controller.signal)) return null;
  phase.stage = "validating";
  const tool = state.tools.find((entry) => entry.name === params?.name);
  if (!tool) return { jsonRpcError: { code: -32602, message: `unknown tool ${params?.name}` } };
  const checked = validateToolArguments(tool.name, tool.definition?.parameters, params?.arguments ?? {}, state.sdkValidate);
  if (!checked.ok) return textResult(checked.message, true);
  const callArgs = applyAntigravityDefaults(tool.name, checked.args);
  const { args } = tool.name === "ultraterm_subagents" ? await withOwnerDefault(callArgs) : { args: callArgs };
  if (!guard.canReply(controller.signal)) return null;
  if (requiresHostSessionMaterialization(tool.name, args)) {
    await state.ensureHostSession?.();
    if (!guard.canReply(controller.signal)) return null;
  }
  const context = state.session.extensionRunner.createContext();
  const foregroundWait = tool.name === "ultraterm_subagents" && args.background === false;
  const dispatchArgs = foregroundWait ? { ...args, background: true } : { ...args };
  if (tool.name === "ultraterm_hub") {
    phase.action = typeof args.action === "string" ? args.action : "";
    if (args.action === "wait") dispatchArgs.timeoutMs = hubWaitBudgetMs(args.timeoutMs, deadlineAt - Date.now(), CALL_DEADLINE_MS);
  }
  const token = params?._meta?.progressToken;
  let step = 0;
  let last = 0;
  const onUpdate = (update) => {
    // Event pointers keep flowing after the reply: a late run still surfaces stall/route_hop.
    if (isPlainObject(update?.details?.run)) recordRunEvents(state, update.details.run);
    if (token === undefined) return;
    // Progress that arrives after the final reply (or after a cancel) is dropped.
    if (!guard.canUpdate(controller.signal)) return;
    const now = Date.now();
    if (now - last < 1000) return;
    last = now;
    const msg = (Array.isArray(update?.content) ? update.content : [])
      .map((part) => (part?.type === "text" ? part.text : ""))
      .join("\n")
      .slice(0, 2000);
    if (msg) {
      send({
        jsonrpc: "2.0",
        method: "notifications/progress",
        params: { progressToken: token, progress: ++step, message: msg },
      });
    }
  };
  phase.stage = "executing";
  const result = await tool.definition.execute(`agy-${id}`, dispatchArgs, controller.signal, onUpdate, context);
  // Recorded before any reply check so a late or cancelled call still writes its pointers.
  recordRunEvents(state, result?.details?.run);
  if (tool.name === "ultraterm_subagents") phase.runId = extractRunId(result);
  if (foregroundWait && guard.canReply(controller.signal)) {
    return boundedForegroundWait({
      id,
      state,
      runId: phase.runId,
      dispatchResult: result,
      dispatchArgs,
      context,
      deadlineAt,
      phase,
      signal: controller.signal,
    });
  }
  return presentResult(tool.name, dispatchArgs, result);
}

async function handleToolsCall(id, params) {
  const deadlineAt = Date.now() + CALL_DEADLINE_MS;
  const controller = new AbortController();
  // Register before awaiting `ready`, otherwise a notifications/cancelled that lands
  // while the host session is still starting has nothing to abort and is lost.
  if (id !== undefined && id !== null) inflight.set(id, controller);
  const guard = createReplyGuard();
  const phase = { stage: "starting", tool: typeof params?.name === "string" ? params.name : "", action: "", runId: "" };
  // `settled` never rejects, so neither the race nor a late outcome can surface as an
  // unhandled rejection.
  const settled = runToolsCall(id, params, { controller, guard, phase, deadlineAt }).then(
    (value) => ({ value }),
    (error) => ({ error })
  );
  try {
    const outcome = await raceDeadline(settled, deadlineAt);
    if (outcome === DEADLINE) {
      if (guard.canReply(controller.signal)) reply(id, withStaleBridgeNote(deadlineReply(phase)));
      guard.finish();
      void settled.then((late) => {
        const what = `${phase.tool || "tools/call"}${phase.runId ? ` run ${phase.runId}` : ""}`;
        if ("error" in late) log(`late failure of ${what} after the ${seconds(CALL_DEADLINE_MS)}s call deadline (already answered): ${late.error?.message ?? late.error}`);
        else log(`late result of ${what} after the ${seconds(CALL_DEADLINE_MS)}s call deadline (already answered; not sent)`);
        if (TOOL_NAMES.includes(phase.tool)) void routeNotice?.refresh();
      });
      return;
    }
    if (!guard.canReply(controller.signal)) return; // A cancelled request gets no result at all (MCP spec).
    if ("error" in outcome) {
      reply(id, withStaleBridgeNote(textResult(String(outcome.error?.message ?? outcome.error), true)));
    } else if (outcome.value?.jsonRpcError) {
      fail(id, outcome.value.jsonRpcError.code, outcome.value.jsonRpcError.message);
    } else if (outcome.value) {
      reply(id, withStaleBridgeNote(outcome.value));
    }
    if (TOOL_NAMES.includes(phase.tool) && phase.stage !== "starting") void routeNotice?.refresh();
  } finally {
    guard.finish();
    inflight.delete(id);
  }
}

function appendUsapEvents(eventsPath, records) {
  if (!eventsPath || !Array.isArray(records) || records.length === 0) return;
  const payload = `${records.map((record) => JSON.stringify(record)).join("\n")}\n`;
  void fs
    .mkdir(path.dirname(eventsPath), { recursive: true, mode: 0o700 })
    .then(() => fs.appendFile(eventsPath, payload, { mode: 0o600 }))
    .catch((error) => log(`could not append USAP event pointer: ${error?.message ?? error}`));
}

function textParts(result) {
  const parts = Array.isArray(result?.content) ? result.content : [];
  const content = parts.map((part) => (part?.type === "text" ? { type: "text", text: part.text } : null)).filter(Boolean);
  return content.length ? content : [{ type: "text", text: JSON.stringify(result?.details ?? result ?? null) }];
}

async function handle(message) {
  const method = message?.method;
  const params = message?.params;
  const id = message?.id;
  if (method === "initialize") {
    return reply(id, {
      protocolVersion: params?.protocolVersion ?? "2025-06-18",
      capabilities: { tools: {} },
      serverInfo: { name: "steak-antigravity-usap", version: PLUGIN_VERSION },
    });
  }
  if (method === "ping") return reply(id, {});
  if (method === "notifications/cancelled") {
    inflight.get(params?.requestId)?.abort();
    return;
  }
  if (method?.startsWith("notifications/")) return;
  if (method === "tools/list") {
    try {
      const { tools } = await ready;
      return reply(id, {
        tools: tools.map(({ name, definition }) => adaptToolForAntigravity(name, definition)),
      });
    } catch (error) {
      log(`unavailable: ${error?.message ?? error}`);
      return reply(id, { tools: [] });
    }
  }
  if (method === "tools/call") return handleToolsCall(id, params);
  if (id !== undefined) fail(id, -32601, `method not found: ${method}`);
}

function invokedDirectly() {
  if (!process.argv[1]) return false;
  try {
    if (pathToFileURL(process.argv[1]).href === import.meta.url) return true;
    return realpathSync(process.argv[1]) === fileURLToPath(import.meta.url);
  } catch {
    return false;
  }
}

if (invokedDirectly()) {
  // Never leak parent UI Mode transcript or parent pane/harness identity to spawned workers.
  for (const key of Object.keys(process.env)) {
    if (
      key.startsWith("ULTRATERM_UI_") ||
      key === "ULTRATERM_MAIN_SCREEN" ||
      key === "CLAUDE_CODE_SESSION_ID" ||
      key === "STEAK_ANTIGRAVITY_OWNED_PATHS"
    ) {
      delete process.env[key];
    }
  }

  const parentPid = process.env.STEAK_ANTIGRAVITY_PARENT_PID ?? "";
  // This bridge's version record for `steak-antigravity doctor` (StaleBridge), written
  // before the slow Pi start so a bridge that never finishes starting is still listed.
  const statePath = dataDir ? bridgeStatePath(dataDir) : null;
  let cleanedUp = false;
  if (statePath) {
    void writePrivateFileAtomic(statePath, `${JSON.stringify(bridgeStateRecord({ parentPid }))}\n`).then(
      () => {
        if (cleanedUp) removeOwnedFileSync(statePath); // exited while the write was in flight
      },
      (error) => log(`BridgeStateWriteFailed: ${statePath}: ${error?.message ?? error}`)
    );
  }
  const cleanupSync = () => {
    if (cleanedUp) return;
    cleanedUp = true;
    if (statePath) removeOwnedFileSync(statePath);
    routeNotice?.cleanupSync();
  };
  process.on("exit", cleanupSync);

  ready = start();
  ready.then(
    (state) => {
      const deferred = state.isHostSessionMaterialized?.() === false ? " (deferred)" : "";
      log(`ready; host session ${state.hostSession ?? "(in memory)"}${deferred}`);
      // Route availability for the PreInvocation hook: once now, after every USAP call,
      // and every ROUTE_NOTICE_REFRESH_MS otherwise. Keyed by the same ancestor PID as
      // usap-events/<pid>.jsonl.
      const noticePath = routeNoticePath(dataDir, parentPid);
      if (!noticePath || cleanedUp) return;
      routeNotice = createRouteNoticeRefresher({ filePath: noticePath, probe: () => probeRouteAvailability(state.session), logger: log });
      void routeNotice.refresh();
      setInterval(() => void routeNotice?.refresh(), ROUTE_NOTICE_REFRESH_MS).unref();
    },
    (error) => log(`failed: ${error?.stack ?? error}`)
  );

  const input = createInterface({ input: process.stdin });
  input.on("line", (line) => {
    const parsed = parseMessage(line);
    if (parsed.kind === "empty") return;
    if (parsed.kind === "parse-error") return fail(null, PARSE_ERROR, "parse error");
    // `null`, numbers, strings and arrays are not JSON-RPC requests.
    if (parsed.kind !== "request") return fail(null, INVALID_REQUEST, "invalid request");
    const message = parsed.message;
    void handle(message).catch((error) => {
      const id = message?.id;
      if (id !== undefined && id !== null) fail(id, INTERNAL_ERROR, String(error?.message ?? error));
    });
  });
  let shuttingDown = false;
  const shutdown = () => {
    if (shuttingDown) return;
    shuttingDown = true;
    for (const controller of inflight.values()) controller.abort();
    inflight.clear();
    // Drop the per-PID version record and the route notice right away; `exit` repeats it.
    cleanupSync();
    // Stops the workers first; a hung start() cannot keep the bridge alive past the bound.
    void stopWorkers(ready).finally(() => process.exit(0));
  };
  // A reply to a client that already left must not end this process before the workers have.
  process.stdout.on("error", (error) => log(`stdout closed: ${error?.message ?? error}`));
  input.on("close", shutdown);
  for (const signal of ["SIGTERM", "SIGHUP", "SIGINT"]) process.on(signal, shutdown);
}
