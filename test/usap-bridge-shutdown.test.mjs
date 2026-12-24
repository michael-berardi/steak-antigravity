// Regression tests for usap-bridge.mjs: closing the MCP server stops the workers first, a
// refused dispatch is reported as an error, and claude-code routes are offered only when they can run.
// A stand-in Pi SDK and stand-in worker processes drive the real bridge; no model is called.
import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { workersServeClaudeCode } from "../lib/usap-bridge.mjs";

const BRIDGE = fileURLToPath(new URL("../lib/usap-bridge.mjs", import.meta.url));
const SESSION = "11111111-2222-4333-8444-555555555555";

const FAKE_SDK = `
import { spawn } from "node:child_process";
import { writeFileSync } from "node:fs";
import * as path from "node:path";
const DIR = process.env.FAKE_DIR;
export const getAgentDir = () => DIR;
export class DefaultResourceLoader { async reload() {} }
export class SessionManager {
  static create() { return { getSessionFile: () => path.join(DIR, "sessions", "host.jsonl"), setSessionFile() {} }; }
  static open() { return SessionManager.create(); }
}
const tool = (name) => ({ name, description: name, parameters: { type: "object" }, async execute(_id, args) {
  if (args.goal === "refuse") return { isError: true, content: [{ type: "text", text: "Dispatch validation failed: nope" }] };
  if (args.goal === "throw") throw new Error("launch failed");
  if (args.goal === "worker") {
    // As Steak Pi launches a CLI worker: detached, its own group, and here deaf to SIGTERM.
    const script = process.env.FAKE_DEAF === "1" ? 'trap "" TERM; sleep 60' : "sleep 60";
    const child = spawn("/bin/sh", ["-c", script], { detached: true, stdio: "ignore" });
    child.unref();
    writeFileSync(path.join(DIR, "worker.pid"), String(child.pid));
  }
  return { content: [{ type: "text", text: "started" }] };
} });
export async function createAgentSession() {
  return { session: {
    modelRegistry: { find: () => ({}), async refresh() {} },
    async setModel() {},
    getToolDefinition: tool,
    subscribe() {},
    extensionRunner: {
      createContext: () => ({}),
      async emit(event) {
        if (event.type !== "session_shutdown") return;
        await new Promise((resolve) => setTimeout(resolve, 300));
        writeFileSync(path.join(DIR, "stopped"), event.reason);
      },
    },
    dispose() {},
  } };
}
`;

const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
const until = async (check, what, ms = 8_000) => {
  const deadline = Date.now() + ms;
  while (!check()) {
    assert.ok(Date.now() < deadline, `timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
};

async function bridge(t, env = {}) {
  const dir = mkdtempSync(path.join(tmpdir(), "usap-bridge-shutdown-"));
  writeFileSync(path.join(dir, "sdk.mjs"), FAKE_SDK);
  const child = spawn(process.execPath, [BRIDGE, path.join(dir, "sdk.mjs"), dir, dir, SESSION, "parent-model"],
    { env: { ...process.env, HOME: dir, CLAUDE_PID: "", FAKE_DIR: dir, ...env }, stdio: ["pipe", "pipe", "pipe"] });
  const replies = new Map();
  let buffer = "";
  child.stdout.on("data", (chunk) => {
    buffer += chunk;
    for (let at = buffer.indexOf("\n"); at >= 0; at = buffer.indexOf("\n")) {
      const message = JSON.parse(buffer.slice(0, at));
      buffer = buffer.slice(at + 1);
      replies.set(message.id, message);
    }
  });
  child.stderr.resume();
  const exited = new Promise((resolve) => child.on("exit", (code, signal) => resolve({ code, signal })));
  t.after(() => {
    child.kill("SIGKILL");
    const file = path.join(dir, "worker.pid");
    if (existsSync(file)) try { process.kill(-Number(readFileSync(file, "utf8")), "SIGKILL"); } catch { /* gone */ }
    rmSync(dir, { recursive: true, force: true });
  });
  let id = 0;
  const call = async (goal, extra = {}) => {
    const n = ++id;
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: n, method: "tools/call",
      params: { name: "ultraterm_subagents", arguments: { goal, model: "p/m", tasks: [], ...extra } } })}\n`);
    await until(() => replies.has(n), `reply ${n}`);
    return replies.get(n).result;
  };
  const startWorker = async () => {
    await call("worker");
    const pid = Number(readFileSync(path.join(dir, "worker.pid"), "utf8"));
    assert.ok(alive(pid), "worker is running");
    return pid;
  };
  return { child, dir, call, exited, startWorker };
}

for (const how of ["stdin EOF", "SIGTERM", "SIGINT", "SIGHUP"]) {
  test(`${how} awaits the extension's shutdown and leaves no worker`, async (t) => {
    const b = await bridge(t);
    const pid = await b.startWorker();
    if (how === "stdin EOF") b.child.stdin.end(); else b.child.kill(how);
    assert.deepEqual(await b.exited, { code: 0, signal: null });
    assert.equal(readFileSync(path.join(b.dir, "stopped"), "utf8"), "quit", "session_shutdown was awaited");
    await until(() => !alive(pid), "the worker to die", 1_000);
  });
}

test("a worker that ignores SIGTERM is killed before the bounded exit", async (t) => {
  const b = await bridge(t, { FAKE_DEAF: "1" });
  const pid = await b.startWorker();
  await new Promise((resolve) => setTimeout(resolve, 200));
  const at = Date.now();
  b.child.stdin.end();
  assert.equal((await b.exited).code, 0);
  assert.ok(Date.now() - at < 8_000, "shutdown is bounded");
  await until(() => !alive(pid), "the worker to die", 1_000);
});

test("refused and thrown dispatches are errors; accepted ones are not", async (t) => {
  const b = await bridge(t);
  assert.equal((await b.call("refuse")).isError, true);
  assert.equal((await b.call("throw")).isError, true);
  assert.equal((await b.call("fine")).isError, false);
});

test("routes are offered only when Steak Pi's workers can run them", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "usap-bridge-steak-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(path.join(dir, "extensions", "claude-code"), { recursive: true });
  mkdirSync(path.join(dir, "src", "subagents"), { recursive: true });
  writeFileSync(path.join(dir, "extensions", "claude-code", "index.ts"), "");
  writeFileSync(path.join(dir, "src", "subagents", "pi-worker.ts"), "// no claude-code provider\n");
  assert.equal(workersServeClaudeCode(dir), false);
  writeFileSync(path.join(dir, "src", "subagents", "pi-worker.ts"), "runtime.registerNativeProvider(createClaudeCodeProvider());\n");
  assert.equal(workersServeClaudeCode(dir), true);
});

test("a refused dispatch with background:false is an error, not a run to wait for", async (t) => {
  const b = await bridge(t);
  const result = await b.call("refuse", { background: false });
  assert.equal(result.isError, true);
  assert.doesNotMatch(result.content.map((part) => part.text).join("\n"), /continues in the background/);
});
