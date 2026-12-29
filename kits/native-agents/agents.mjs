import { execFile } from "node:child_process";
import { mkdir, mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, isAbsolute, join } from "node:path";
import { promisify } from "node:util";

const exec = promisify(execFile);
const support = () => join(homedir(), "Library/Application Support/Cherry Flow");
const flag = (name, value) => value ? [`--${name}=${value}`] : [];

async function withPrompt(text, run) {
  const dir = await mkdtemp(join(tmpdir(), "cherry-agent-"));
  try {
    const file = join(dir, "prompt.md");
    await writeFile(file, text, { mode: 0o600 });
    return await run(file);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

function workingDirectory(clone, project) {
  if (clone != null) {
    if (typeof clone.path !== "string" || !isAbsolute(clone.path)) throw new Error("Expected an absolute task clone path");
    return clone.path;
  }
  if (!project || project === "." || project === ".." || basename(project) !== project) {
    throw new Error("Expected a Cherry Flow workspace project name");
  }
  return join(support(), "workspaces", project);
}

async function gitRoot(dir) {
  try {
    const { stdout } = await exec("git", ["rev-parse", "--show-toplevel"], { cwd: dir, timeout: 30_000 });
    if (await realpath(stdout.trim()) === await realpath(dir)) return;
  } catch {}
  await exec("git", ["init", "--quiet", dir], { timeout: 30_000 });
}

export function agentCli({ bin = join(support(), "bin/cherry-flow") } = {}) {
  async function agent(args) {
    let stdout;
    try {
      ({ stdout } = await exec(bin, ["agent", ...args], { timeout: 120_000, maxBuffer: 8 * 1024 * 1024 }));
    } catch (error) {
      let detail;
      try { detail = JSON.parse(error.stdout).error; } catch {}
      throw new Error(detail || `cherry-flow agent ${args[0]} failed (${error.code ?? "no exit code"})`);
    }
    try { return JSON.parse(stdout); }
    catch { throw new Error(`cherry-flow agent ${args[0]} returned invalid JSON`); }
  }
  const threadCommand = (action, thread, ...args) => agent([action, "--thread", thread, ...args]);
  const selection = ({ provider, model, effort }) => ["--provider", provider, ...flag("model", model), ...flag("effort", effort)];
  return {
    async start({ project, workspaceProject = project, clone, title, prompt, card, role, access, ...pick }) {
      const cwd = workingDirectory(clone, workspaceProject);
      // A project without task clones yet may have no workspace, and CherryAgent refuses a missing folder.
      if (clone == null) {
        await mkdir(cwd, { recursive: true });
        // Full access runs only at the root of a Git work tree (ClaudeDriver), so a workspace becomes an empty repository.
        if (access === "full") await gitRoot(cwd);
      }
      const result = await withPrompt(prompt, (file) => agent([
        "new", "--cwd", cwd, "--prompt-file", file, ...selection(pick),
        ...flag("title", title), ...flag("card", card), ...flag("role", role), ...flag("access", access),
      ]));
      if (typeof result?.thread !== "string" || !result.thread.startsWith("cf-")) {
        throw new Error("cherry-flow agent new returned no native thread ID");
      }
      return result.thread;
    },
    // A delivery ID makes a send idempotent: CherryAgent sends nothing when the session already has it (CF-645).
    send: (id, prompt, { cwd, delivery } = {}) =>
      withPrompt(prompt, (file) => threadCommand("send", id, "--prompt-file", file, ...flag("cwd", cwd), ...flag("delivery", delivery))),
    status: (id) => threadCommand("status", id),
    read: async (id) => (await threadCommand("read", id))?.text ?? "",
    pending: (id) => threadCommand("pending", id),
    answer: (id, request, text) => withPrompt(text, (file) => threadCommand("answer", id, "--request", request, "--prompt-file", file)),
    stop: (id) => threadCommand("stop", id),
    settle: (id) => threadCommand("settle", id),
    modelSelection: (id) => threadCommand("model", id),
    limits: () => agent(["limits"]),
    switchTo: (id, pick) => threadCommand("switch", id, ...selection(pick)),
  };
}

export function routedAgents({ native, legacy }) {
  const methods = ["send", "status", "read", "pending", "answer", "stop", "settle", "modelSelection", "switchTo"];
  // Native threads that get their sends with a delivery ID while withDelivery runs; legacy threads never do.
  const deliveries = new Map();
  return {
    start: (options) => native.start(options),
    ...Object.fromEntries(methods.map((method) => [method, (id, ...args) =>
      (id.startsWith("cf-") ? native : legacy)[method](id, ...args)])),
    send: (id, prompt, options = {}) => id.startsWith("cf-")
      ? native.send(id, prompt, deliveries.has(id) ? { ...options, delivery: deliveries.get(id) } : options)
      : legacy.send(id, prompt, options),
    async withDelivery(thread, delivery, work) {
      deliveries.set(thread, delivery);
      try { return await work(); } finally { deliveries.delete(thread); }
    },
    async limits() {
      const [current, old] = await Promise.all([
        native.limits(),
        Promise.resolve().then(() => legacy.limits()).catch(() => []),
      ]);
      return [...current, ...old];
    },
  };
}
