// Lazy host-session materialization tests for lib/usap-bridge.mjs.
// Uses a stand-in Pi SDK that mirrors Pi's SessionManager deferred-flush semantics.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { requiresHostSessionMaterialization } from "../lib/usap-bridge.mjs";

const ROOT = fileURLToPath(new URL("../", import.meta.url));
const SESSION_UUID = "2a1b0c9d-8e7f-4a6b-9c5d-4e3f2a1b0c9d";

// Mirrors Pi's SessionManager: create() keeps flushed=false so setup entries
// (session header, model_change, thinking_level_change) stay in memory until
// the file is materialized and reopened via setSessionFile().
const PI_LIKE_SDK_SOURCE = `
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import * as path from "node:path";

const AGENT_DIR = process.env.FAKE_AGENT_DIR;
let seq = 0;

function parseEntries(file) {
  return readFileSync(file, "utf8")
    .split(/\\r?\\n/)
    .filter((line) => line.trim())
    .map((line) => JSON.parse(line));
}

export function getAgentDir() {
  return AGENT_DIR;
}

export class DefaultResourceLoader {
  async reload() {}
}

export class SessionManager {
  constructor(cwd, sessionFile) {
    this.cwd = cwd;
    this.sessionDir = path.join(AGENT_DIR, "sessions", "encoded-cwd");
    mkdirSync(this.sessionDir, { recursive: true });
    this.flushed = false;
    this.fileEntries = [];
    this.sessionId = "";
    this.sessionFile = "";
    if (sessionFile) {
      this.setSessionFile(sessionFile);
    } else {
      this.newSession();
    }
  }

  newSession() {
    seq += 1;
    this.sessionId = "pi-sess-" + process.pid + "-" + seq;
    this.fileEntries = [
      { type: "session", version: 3, id: this.sessionId, timestamp: "2026-12-03T00:00:00.000Z", cwd: this.cwd },
    ];
    this.flushed = false;
    this.sessionFile = path.join(this.sessionDir, "2026-12-03T00-00-00_" + this.sessionId + ".jsonl");
    return this.sessionFile;
  }

  setSessionFile(sessionFile) {
    this.sessionFile = path.resolve(sessionFile);
    if (existsSync(this.sessionFile)) {
      const entries = parseEntries(this.sessionFile);
      if (entries.length === 0) {
        const explicitPath = this.sessionFile;
        this.newSession();
        this.sessionFile = explicitPath;
        writeFileSync(this.sessionFile, this.fileEntries.map((e) => JSON.stringify(e)).join("\\n") + "\\n");
        this.flushed = true;
        return;
      }
      this.fileEntries = entries;
      const header = entries.find((e) => e.type === "session");
      if (header?.id) this.sessionId = header.id;
      this.flushed = true;
    } else {
      const explicitPath = this.sessionFile;
      this.newSession();
      this.sessionFile = explicitPath;
    }
  }

  getSessionId() { return this.sessionId; }
  getSessionFile() { return this.sessionFile; }
  getHeader() { return this.fileEntries.find((e) => e.type === "session") ?? null; }
  getEntries() { return this.fileEntries.filter((e) => e.type !== "session"); }

  _append(entry) {
    this.fileEntries.push(entry);
    if (this.flushed) {
      appendFileSync(this.sessionFile, JSON.stringify(entry) + "\\n");
    }
  }

  appendModelChange(provider, modelId) {
    this._append({ type: "model_change", id: "m-" + this.fileEntries.length, provider, modelId });
  }

  appendThinkingLevelChange(thinkingLevel) {
    this._append({ type: "thinking_level_change", id: "t-" + this.fileEntries.length, thinkingLevel });
  }

  appendCustomEntry(customType, data) {
    this._append({ type: "custom", id: "c-" + this.fileEntries.length, customType, data });
  }

  static create(cwd) { return new SessionManager(cwd); }
  static open(file) { return new SessionManager(process.cwd(), file); }
}

export function createAgentSession({ sessionManager }) {
  sessionManager.appendThinkingLevelChange("medium");
  const definition = (name) => ({
    name,
    description: "stand-in " + name,
    parameters:
      name === "ultraterm_subagents"
        ? { type: "object", required: ["goal", "tasks"], properties: { goal: { type: "string" }, tasks: { type: "array", minItems: 1 }, background: { type: "boolean" } } }
        : { type: "object", required: ["action"], properties: { action: { type: "string", enum: ["list", "routes", "status", "resume", "cancel", "send", "redirect"] }, runId: { type: "string" } } },
    async execute(_callId, args, _signal, _onUpdate, ctx) {
      const ownerId = ctx.sessionManager.getSessionId();
      const ownerFile = ctx.sessionManager.getSessionFile();
      const existedAtExecute = existsSync(ownerFile);
      if (name === "ultraterm_subagents") {
        ctx.sessionManager.appendCustomEntry("ultraterm-subagents-telemetry", { runId: "run-lazy-1", ownerId });
        return {
          content: [{ type: "text", text: "Started USAP run run-lazy-1" }],
          details: { run: { runId: "run-lazy-1", state: "running", tasks: [{ taskId: "t1", label: "L", state: "running" }] }, ownerId, ownerFile, existedAtExecute },
        };
      }
      return {
        content: [{ type: "text", text: "hub " + args.action + " ok (existed=" + existedAtExecute + ", id=" + ownerId + ")" }],
        details: { action: args.action, ownerId, ownerFile, existedAtExecute },
      };
    },
  });

  const extensionRunner = { createContext: () => ({ sessionManager }) };
  return {
    session: {
      modelRegistry: { find: (provider, id) => ({ provider, id }) },
      setModel: async (model) => {
        sessionManager.appendModelChange(model.provider, model.id);
      },
      getToolDefinition: (name) => definition(name),
      subscribe: () => {},
      dispose: () => {},
      extensionRunner,
    },
  };
}
`;

function listSessionFiles(agentDir) {
  const root = join(agentDir, "sessions");
  if (!existsSync(root)) return [];
  const found = [];
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.isFile() && entry.name.endsWith(".jsonl")) found.push(full);
    }
  };
  walk(root);
  return found.sort();
}

function runBridgeSession({ dir, agentDir, dataDir, sdkPath, lines = [], probes = [], closeAfterMs = 1200, env = {} }) {
  return new Promise((resolve, reject) => {
    const child = spawn(
      process.execPath,
      ["--no-warnings", join(ROOT, "lib/usap-bridge.mjs"), sdkPath, ROOT, dataDir, SESSION_UUID, "antigravity"],
      {
        cwd: dir,
        env: {
          ...process.env,
          FAKE_AGENT_DIR: agentDir,
          STEAK_ANTIGRAVITY_WORKSPACE_CWD: dir,
          ...env,
        },
        stdio: ["pipe", "pipe", "pipe"],
      }
    );
    const messages = [];
    let buffered = "";
    child.stdout.on("data", (chunk) => {
      buffered += chunk.toString("utf8");
      let idx;
      while ((idx = buffered.indexOf("\n")) >= 0) {
        const line = buffered.slice(0, idx);
        buffered = buffered.slice(idx + 1);
        if (line.trim()) messages.push(JSON.parse(line));
      }
    });
    const stderrChunks = [];
    child.stderr.on("data", (chunk) => stderrChunks.push(chunk));
    const probed = [];
    const timers = [
      ...lines.map(([at, payload]) =>
        setTimeout(() => {
          try {
            child.stdin.write(`${JSON.stringify(payload)}\n`);
          } catch {
            // Bridge already exited.
          }
        }, at)
      ),
      ...probes.map(([at, fn], i) =>
        setTimeout(() => {
          try {
            probed[i] = { value: fn() };
          } catch (error) {
            probed[i] = { error };
          }
        }, at)
      ),
      setTimeout(() => {
        try {
          child.stdin.end();
        } catch {
          // Bridge already exited.
        }
      }, closeAfterMs),
    ];
    const killer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error("bridge timed out"));
    }, 15_000);
    child.on("close", (code, signal) => {
      clearTimeout(killer);
      for (const timer of timers) clearTimeout(timer);
      resolve({ code, signal, pid: child.pid, messages, probed, stderr: Buffer.concat(stderrChunks).toString("utf8") });
    });
  });
}

describe("lazy USAP host session materialization", () => {
  it("classifies which tool calls require host session materialization", () => {
    assert.equal(requiresHostSessionMaterialization("ultraterm_subagents", { goal: "g", tasks: [{ task: "t" }] }), true);
    for (const action of ["list", "routes", "status", "wait", "inbox", "diagnose"]) {
      assert.equal(requiresHostSessionMaterialization("ultraterm_hub", { action }), false, `hub ${action} should stay lazy`);
    }
    for (const action of ["resume", "cancel", "send", "redirect", "record-outcome"]) {
      assert.equal(requiresHostSessionMaterialization("ultraterm_hub", { action, runId: "r1" }), true, `hub ${action} should materialize`);
    }
    assert.equal(requiresHostSessionMaterialization("ultraterm_hub", {}), false);
    assert.equal(requiresHostSessionMaterialization("other_tool", {}), false);
  });

  it("creates no session file, map, or by-pid record when a pane never dispatches a subagent", async () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-lazy-idle-"));
    const agentDir = join(dir, "agent");
    const dataDir = join(dir, "data");
    mkdirSync(join(agentDir, "sessions"), { recursive: true });
    const sdkPath = join(dir, "pi-like-sdk.mjs");
    writeFileSync(sdkPath, PI_LIKE_SDK_SOURCE);
    const parentPid = String(process.pid);

    try {
      const res = await runBridgeSession({
        dir,
        agentDir,
        dataDir,
        sdkPath,
        env: { STEAK_ANTIGRAVITY_PARENT_PID: parentPid },
        lines: [
          [20, { jsonrpc: "2.0", id: 1, method: "initialize", params: {} }],
          [40, { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }],
          [80, { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "ultraterm_hub", arguments: { action: "list" } } }],
          [120, { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "ultraterm_hub", arguments: { action: "routes" } } }],
          [160, { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "ultraterm_subagents", arguments: {} } }],
        ],
        closeAfterMs: 700,
      });

      assert.equal(res.code, 0, res.stderr);
      assert.equal(res.messages.find((m) => m.id === 2)?.result?.tools?.length, 2);
      assert.equal(res.messages.find((m) => m.id === 3)?.result?.isError, false);
      assert.equal(res.messages.find((m) => m.id === 4)?.result?.isError, false);
      assert.equal(res.messages.find((m) => m.id === 5)?.result?.isError, true, "invalid dispatch must be rejected without materializing");
      assert.deepEqual(listSessionFiles(agentDir), [], "idle pane must leave zero Pi session files");
      assert.equal(existsSync(join(dataDir, "usap", `${SESSION_UUID}.json`)), false, "idle pane must not write session map");
      assert.equal(existsSync(join(dataDir, "usap", "by-pid", `${parentPid}.json`)), false, "idle pane must not write by-pid record");
      assert.match(res.stderr, /\(deferred\)/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("materializes on first dispatch with header + model entries and map/by-pid records, then resumes the same file on restart", async () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-lazy-dispatch-"));
    const agentDir = join(dir, "agent");
    const dataDir = join(dir, "data");
    mkdirSync(join(agentDir, "sessions"), { recursive: true });
    const sdkPath = join(dir, "pi-like-sdk.mjs");
    writeFileSync(sdkPath, PI_LIKE_SDK_SOURCE);
    const parentPid1 = String(process.pid);
    const mapFile = join(dataDir, "usap", `${SESSION_UUID}.json`);
    const byPidFile1 = join(dataDir, "usap", "by-pid", `${parentPid1}.json`);

    try {
      // First bridge life: idle -> list -> dispatch.
      const first = await runBridgeSession({
        dir,
        agentDir,
        dataDir,
        sdkPath,
        env: { STEAK_ANTIGRAVITY_PARENT_PID: parentPid1 },
        lines: [
          [20, { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "ultraterm_hub", arguments: { action: "list" } } }],
          [350, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "ultraterm_subagents", arguments: { goal: "g", tasks: [{ label: "L", task: "do work" }] } } }],
        ],
        probes: [
          [250, () => ({ files: listSessionFiles(agentDir), map: existsSync(mapFile), byPid: existsSync(byPidFile1) })],
        ],
        closeAfterMs: 900,
      });

      assert.equal(first.code, 0, first.stderr);
      assert.deepEqual(first.probed[0]?.value, { files: [], map: false, byPid: false }, "nothing materialized before first dispatch");

      const filesAfterFirst = listSessionFiles(agentDir);
      assert.equal(filesAfterFirst.length, 1, `expected exactly one session file, got ${JSON.stringify(filesAfterFirst)}`);
      const sessionFile = filesAfterFirst[0];
      assert.equal(statSync(sessionFile).mode & 0o777, 0o600, "session file must be owner-only 0600");

      const entries = readFileSync(sessionFile, "utf8")
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line));
      assert.equal(entries[0].type, "session", "first line must be the session header");
      assert.ok(entries.some((e) => e.type === "thinking_level_change"), "thinking_level_change must be flushed");
      assert.ok(
        entries.some((e) => e.type === "model_change" && e.provider === "antigravity" && e.modelId === "antigravity"),
        "parent model_change must be flushed"
      );
      assert.ok(
        entries.some((e) => e.type === "custom" && e.customType === "ultraterm-subagents-telemetry" && e.data?.ownerId === entries[0].id),
        "post-materialization telemetry entry must flush to disk with the same session id"
      );

      // Verify ownerSessionId was stable between the pre-dispatch `list` and the materialized `dispatch`.
      const listReplyText = first.messages.find((m) => m.id === 1)?.result?.content?.map((c) => c.text).join("\n") ?? "";
      assert.ok(listReplyText.includes(`existed=false, id=${entries[0].id}`), `unexpected list reply: ${listReplyText}`);

      assert.equal(existsSync(mapFile), true, "map file must exist after first dispatch");
      assert.equal(statSync(mapFile).mode & 0o777, 0o600);
      const savedMap = JSON.parse(readFileSync(mapFile, "utf8"));
      assert.equal(savedMap.sessionId, SESSION_UUID);
      assert.equal(realpathSync(savedMap.sessionFile), realpathSync(sessionFile));

      assert.equal(existsSync(byPidFile1), true, "by-pid file must exist after first dispatch");
      assert.equal(statSync(byPidFile1).mode & 0o777, 0o600);
      const savedByPid1 = JSON.parse(readFileSync(byPidFile1, "utf8"));
      assert.equal(savedByPid1.parentPid, Number(parentPid1));
      assert.equal(savedByPid1.bridgePid, first.pid);
      assert.equal(savedByPid1.sessionId, SESSION_UUID);
      assert.equal(realpathSync(savedByPid1.sessionFile), realpathSync(sessionFile));

      // Second bridge life (restart with existing map): resumes the same file immediately.
      const parentPid2 = "999999";
      const byPidFile2 = join(dataDir, "usap", "by-pid", `${parentPid2}.json`);
      const second = await runBridgeSession({
        dir,
        agentDir,
        dataDir,
        sdkPath,
        env: { STEAK_ANTIGRAVITY_PARENT_PID: parentPid2 },
        lines: [
          [50, { jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "ultraterm_hub", arguments: { action: "list" } } }],
        ],
        closeAfterMs: 700,
      });

      assert.equal(second.code, 0, second.stderr);
      assert.deepEqual(listSessionFiles(agentDir), filesAfterFirst, "restart must resume the existing file, not allocate a second one");
      const resumedListText = second.messages.find((m) => m.id === 10)?.result?.content?.map((c) => c.text).join("\n") ?? "";
      assert.ok(resumedListText.includes(`existed=true, id=${entries[0].id}`), `restart must keep the same session id: ${resumedListText}`);
      assert.equal(existsSync(byPidFile2), true, "resumed bridge must publish by-pid for the new parent pid");
      const savedByPid2 = JSON.parse(readFileSync(byPidFile2, "utf8"));
      assert.equal(realpathSync(savedByPid2.sessionFile), realpathSync(sessionFile));
      const resumedEntries = readFileSync(sessionFile, "utf8")
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line));
      assert.equal(resumedEntries[0].id, entries[0].id);
      assert.ok(resumedEntries.length > entries.length, "resumed session continues appending to the same file");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("materializes before a state-mutating hub action such as resume", async () => {
    const dir = mkdtempSync(join(tmpdir(), "steak-antigravity-lazy-hub-"));
    const agentDir = join(dir, "agent");
    const dataDir = join(dir, "data");
    mkdirSync(join(agentDir, "sessions"), { recursive: true });
    const sdkPath = join(dir, "pi-like-sdk.mjs");
    writeFileSync(sdkPath, PI_LIKE_SDK_SOURCE);

    try {
      const res = await runBridgeSession({
        dir,
        agentDir,
        dataDir,
        sdkPath,
        env: { STEAK_ANTIGRAVITY_PARENT_PID: "" },
        lines: [
          [50, { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "ultraterm_hub", arguments: { action: "resume", runId: "run-1" } } }],
        ],
        closeAfterMs: 700,
      });

      assert.equal(res.code, 0, res.stderr);
      const replyText = res.messages.find((m) => m.id === 1)?.result?.content?.map((c) => c.text).join("\n") ?? "";
      assert.match(replyText, /existed=true/, "session file must be materialized before resume executes");
      assert.equal(listSessionFiles(agentDir).length, 1);
      assert.equal(existsSync(join(dataDir, "usap", `${SESSION_UUID}.json`)), true);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
