#!/usr/bin/env node
// Installs the project rule beside the existing step-14 dispatcher merge hook.
import { constants, copyFileSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const [verb, dir] = process.argv.slice(2);
const feature = /^( +)if \(s\.base && s\.base\.startsWith\("feature\/"\)\) \{$/m;
const approval = /^( +)\{ const g = await riskHook\.gateAndMerge\(card, s, pr\); if \(g\.merged\) return finish\(card, s, g\.cardText\); \}$/m;
const risk = /^ +const riskHook = createRiskHook\(.*\);$/m;
const imports = /^import \{ createRiskHook \} from "\.\/riskHook\.mjs";$/m;
const verifying = /^( +)const pr0 = await gh\.pr\(s\.pr\);$/m;

function before(text, anchor, lines) {
  const hits = [...text.matchAll(new RegExp(anchor.source, "gm"))];
  if (hits.length !== 1) throw new Error(`Expected one dispatcher anchor for ${anchor}, found ${hits.length}`);
  const [line, indent = ""] = hits[0];
  return text.replace(anchor, () => [...lines.map((added) => indent + added), line].join("\n"));
}

try {
  if (!dir || !["check", "apply"].includes(verb)) throw new Error("usage: install.mjs check|apply <dispatcher-dir>");
  const engine = join(dir, "lib", "engine.mjs");
  const source = readFileSync(engine, "utf8");
  if (source.includes("createFeatureMerge")) throw new Error("Feature auto-merge already installed");
  const merge = [
    "const featureMerge = await tryFeatureMerge(s, pr);",
    "if (featureMerge?.text) return finish(card, s, featureMerge.text);",
  ];
  const gate = [...merge,
    "const featureWaitCount = featureMergeWaitCount(s);",
    "if (featureMerge?.waiting && featureWaitCount < MAX_QUIET_WAITS) {",
    "  s.featureMergeWait = { head: s.verifiedHead, verifier: s.verifier, count: featureWaitCount + 1 };",
    '  if (s.phase !== "verifying") enter(s, "verifying");',
    "  return;",
    "}",
    "delete s.featureMergeWait;",
  ];
  let patched = before(source, imports, ['import { createFeatureMerge, featureMergeWaitCount } from "./featureMerge.mjs";']);
  patched = patched.replace(imports, 'import { createRiskHook, MAX_QUIET_WAITS } from "./riskHook.mjs";');
  patched = before(patched, risk, [
    "  const tryFeatureMerge = createFeatureMerge({ cfg, dir: RISK_DISPATCHER_DIR, merge: (...args) => gh.merge(...args) });",
  ]);
  patched = before(patched, feature, gate).replace(feature, '$1if (!featureMerge && s.base && s.base.startsWith("feature/")) {');
  patched = before(patched, verifying, ["if (featureMergeWaitCount(s)) return passed(card, s);"]);
  patched = before(patched, approval, merge);

  if (verb === "apply") {
    const backup = engine + ".before-feature-auto-merge";
    copyFileSync(engine, backup, constants.COPYFILE_EXCL);
    const helper = join(dir, "lib", "featureMerge.mjs");
    copyFileSync(new URL("./featureMerge.mjs", import.meta.url), helper + ".tmp");
    renameSync(helper + ".tmp", helper);
    const temp = engine + ".feature-merge-tmp";
    writeFileSync(temp, patched, { mode: statSync(engine).mode & 0o777 });
    renameSync(temp, engine);
    console.log(`Patched ${engine}; original at ${backup}`);
  } else {
    console.log(`Feature auto-merge anchors found in ${engine}`);
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
