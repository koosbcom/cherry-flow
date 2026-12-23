#!/usr/bin/env node
import { constants, copyFileSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

const imports = `import { prepareModelChanges, runModelChanges } from "./modelChanges.mjs";
import { fileURLToPath as modelChangesPath } from "node:url";
const modelChangesDirectory = modelChangesPath(new URL("..", import.meta.url));
`;
const startup = "  const dry = !!cfg.dryRun;";
const loop = "    for (const [id, s] of Object.entries(state.cards)) {";

export function patchEngine(source) {
  if (source.startsWith(imports)) return source;
  if ([startup, loop].some(anchor => source.split(anchor).length !== 2) ||
      !source.includes("const rcOf =") || !source.includes("const providers =") || !source.includes("async function tick()")) {
    throw new Error("Expected the dispatcher engine with card settings and provider routing");
  }
  const scoped = /(?:function pi34Scoped\(|const pi34Scoped =)/.test(source) ? " || pi34Scoped(s)" : "";
  return imports + source
    .replace(startup, startup + `
  let modelChangesInbox;
  if (!dry && cfg.store?.kind === "cherry") {
    try { modelChangesInbox = prepareModelChanges(modelChangesDirectory); }
    catch (error) { log({ error: \`model change inbox: \${error.message}\` }); }
  }`)
    .replace(loop, `    if (modelChangesInbox) {
      try {
        await runModelChanges({
          inbox: modelChangesInbox, socket: cfg.store.socket, cards, tracked: state.cards, trello, t3, providers, rcOf, save, log,
          blocked: (card, s) => card.list === L.done || card.list === L.discarded${scoped},
        });
      } catch (error) { log({ error: \`model changes: \${error.message}\` }); }
    }

` + loop);
}

function main([mode, engine]) {
  if (!["check", "apply"].includes(mode) || !engine) throw new Error("usage: node patch-engine.mjs check|apply <dispatcher/lib/engine.mjs>");
  const source = readFileSync(engine, "utf8");
  const patched = patchEngine(source);
  if (mode === "check") return;
  if (source !== patched) {
    try { copyFileSync(engine, engine + ".before-chat-builder-model", constants.COPYFILE_EXCL); }
    catch (error) { if (error.code !== "EEXIST") throw error; }
  }
  copyFileSync(new URL("./modelChanges.mjs", import.meta.url), join(dirname(engine), "modelChanges.mjs"));
  if (source !== patched) {
    const staged = engine + `.chat-builder-model.${process.pid}.tmp`;
    writeFileSync(staged, patched, { mode: statSync(engine).mode & 0o777, flag: "wx" });
    renameSync(staged, engine);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
