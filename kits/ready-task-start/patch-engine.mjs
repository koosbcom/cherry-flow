#!/usr/bin/env node
import { constants, copyFileSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

// Preserve the dispatcher-specific admission guards that precede the WIP check.
const loop = /^    for \(const c of ready\) \{\n      const b = businessOf\(c\.name\);\n((?:      if \([^\n]+\) continue;\n)*)      if \(active\(b\) >= \(cfg\.wip\[b\] \?\? 0\)\) continue;\n      try \{ await startCard\(c\); \} catch \(e\) \{ log\(\{ card: c\.shortLink, error: `start: \$\{e\.message\}` \}\); \}\n      save\(\);\n    \}/gm;

const startRequests = (guards) => `    const tryStart = async (c, request) => {
      const b = businessOf(c.name);
${guards.replace(/ continue;$/gm, ' return "policyBlocked";')}      if (active(b) >= (cfg.wip[b] ?? 0)) return "projectFull";
      if (request && request.expiresAt <= Date.now()) return "unconfirmed";
      try { await startCard(c); } catch (e) { log({ card: c.shortLink, error: \`start: \${e.message}\` }); }
      save();
      return c.list === L.building && state.cards[c.id]?.builder ? "started" : "startFailed";
    };
    const attempted = !dry && cfg.store?.kind === "cherry"
      ? await runStartRequests({
          directory: startRequestsDirectory, socket: cfg.store.socket, log,
          start: async (request) => {
            if (Object.hasOwn(state.cards, request.card)) return "alreadyTracked";
            let latest;
            try {
              const current = await trello.lists();
              latest = current.find((l) => l.name === L.ready)?.cards?.find((c) => c.id === request.card);
            } catch (error) {
              log({ card: request.card, error: \`read before start: \${error.message}\` });
              return "startFailed";
            }
            if (!latest || latest.closed || Date.parse(latest.dateLastActivity) !== request.cardActivity) return "notReady";
            if (!claimable(cfg, repoOf(latest.desc), businessOf(latest.name))) return "projectUnavailable";
            return tryStart({ ...latest, list: L.ready }, request);
          },
        })
      : new Set();
    for (const c of ready) {
      if (!attempted.has(c.id)) await tryStart(c);
    }`;

const previousImports = `import { runStartRequests } from "./startRequests.mjs";
import { fileURLToPath as startRequestsPath } from "node:url";
const startRequestsDirectory = startRequestsPath(new URL("..", import.meta.url));
`;

const imports = previousImports.replace("{ runStartRequests }", "{ prepareStartRequests, runStartRequests }");
const startupAnchor = /^  const dry = !!cfg\.dryRun;$/gm;
const startup = `  if (!dry && cfg.store?.kind === "cherry") {
    try { prepareStartRequests(startRequestsDirectory); }
    catch (error) { log({ error: \`start requests: \${error.message}\` }); }
  }`;
const hasScheduler = (source) => source.includes("const attempted = !dry && cfg.store?.kind");

export function patchEngine(source) {
  if (source.includes(imports) && source.includes(startup) && hasScheduler(source)) return source;
  if ([...source.matchAll(startupAnchor)].length !== 1) {
    throw new Error("Expected one known dispatcher startup in lib/engine.mjs");
  }
  const initialized = source.replace(startupAnchor, (line) => line + "\n" + startup);
  if (source.includes(previousImports) && hasScheduler(source)) {
    return initialized.replace(previousImports, imports);
  }
  if ([...source.matchAll(loop)].length !== 1 || source.includes("runStartRequests")) {
    throw new Error("Expected one known Ready scheduling loop in lib/engine.mjs");
  }
  return imports + initialized.replace(loop, (_, guards) => startRequests(guards));
}

function main([mode, engine]) {
  if (!(["check", "apply"].includes(mode) && engine)) {
    throw new Error("usage: node patch-engine.mjs check|apply <dispatcher/lib/engine.mjs>");
  }
  const source = readFileSync(engine, "utf8");
  const patched = patchEngine(source);
  if (mode === "check" || source === patched) return;
  const backup = engine + ".before-ready-task-start";
  try {
    copyFileSync(engine, backup, constants.COPYFILE_EXCL);
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
    if (!hasScheduler(source) && readFileSync(backup, "utf8") !== source) throw error;
  }
  copyFileSync(new URL("./startRequests.mjs", import.meta.url), join(dirname(engine), "startRequests.mjs"));
  const staged = engine + `.ready-task-start.${process.pid}.tmp`;
  writeFileSync(staged, patched, { mode: statSync(engine).mode & 0o777, flag: "wx" });
  renameSync(staged, engine);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
