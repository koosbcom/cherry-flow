import assert from "node:assert/strict";
import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { patchEngine } from "./patch-engine.mjs";
import { dispatcher, installDispatcher, kit, task } from "./fixtures/dispatcher-e2e.mjs";

const own = "https://github.com/owner/x/pull/7";

async function build(t, { head = "dsp/T1", gh = `echo ${head}` } = {}) {
  const installed = await installDispatcher(t);
  const write = (path, script) => {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, "#!/bin/sh\n" + script + "\n");
    chmodSync(path, 0o700);
  };
  write(join(installed.root, "Library/Application Support/Cherry Flow/bin/cherry-flow"), `if [ "$2" = remove ]
then echo '{"note":null,"results":[]}'
else echo '{"status":"created","path":"/clones/example"}'
fi`);
  write(join(installed.root, "bin/gh"), `echo "$@" >> "${installed.root}/gh.log"\n${gh}`);
  const path = process.env.PATH;
  process.env.PATH = join(installed.root, "bin") + ":" + path;
  t.after(() => { process.env.PATH = path; });
  const run = dispatcher(t, installed);
  const card = task("T1");
  await run.tick(card);
  return { ...run, card, end: async (line) => { run.setReply(line); await run.tick(card); return run.state.cards[card.id]; } };
}

test("a builder waiting for its own PR to merge goes to review", async (t) => {
  const run = await build(t);
  const s = await run.end(`RESULT: BLOCKED dependency: ${own} merged`);
  assert.equal(s.phase, "ci");
  assert.equal(s.pr, own);
  assert.equal(run.card.list, "Verifying");
});

test("the short form of its own PR counts too", async (t) => {
  const run = await build(t);
  assert.equal((await run.end("RESULT: BLOCKED dependency: PR #7 merged")).pr, own);
});

for (const [name, options, line] of [
  ["another card's PR", { head: "dsp/T2" }, `RESULT: BLOCKED dependency: ${own} merged`],
  ["an approval", {}, `RESULT: BLOCKED dependency: ${own} approved by sam`],
  ["two PRs", {}, `RESULT: BLOCKED dependency: ${own} merged after https://github.com/owner/x/pull/8`],
  ["another repo's PR", {}, "RESULT: BLOCKED dependency: https://github.com/owner/y/pull/7 merged"],
  ["another reason", {}, `RESULT: BLOCKED access: ${own} merged`],
]) {
  test(`a builder blocked on ${name} stays blocked`, async (t) => {
    const run = await build(t, options);
    const s = await run.end(line);
    assert.notEqual(s.phase, "ci");
    assert.equal(s.pr, undefined);
    assert.deepEqual(s.blockedOn, line.replace("RESULT: BLOCKED ", ""));
  });
}

test("when GitHub cannot say whose PR it is, the next tick asks again", async (t) => {
  const run = await build(t, { gh: "exit 1" });
  await assert.rejects(run.end(`RESULT: BLOCKED dependency: ${own} merged`));
  assert.equal(run.state.cards[run.card.id].phase, "building");
});

test("the installed engine carries the kit's revision", () => {
  const source = readFileSync(join(kit, "patch-engine.mjs"), "utf8");
  const revision = /\/\/ task-clone kit revision \d+/.exec(source)[0];
  const engine = patchEngine(readFileSync(join(kit, "fixtures", "engine.mjs"), "utf8"));
  assert.ok(engine.includes(revision));
});

test("an earlier kit upgrades after the native agents kit changed its correction line", () => {
  const cloneSend = "    await act(action, () => t3.send(s.builder, checkout + prompt));";
  const nativeSend = "    await act(action, () => t3.send(s.builder, checkout + prompt, { cwd: s.cloneBuilder ? s.clone?.path : undefined }));";
  const native = readFileSync(new URL("../native-agents/patch-dispatcher.mjs", import.meta.url), "utf8");
  for (const line of [cloneSend, nativeSend]) assert.ok(native.includes(line), "the native agents kit no longer has this line");

  const current = patchEngine(readFileSync(new URL("fixtures/engine.mjs", import.meta.url), "utf8")).replace(cloneSend, () => nativeSend);
  assert.ok(current.includes(nativeSend));
  const earlier = current.replace(/  \/\/ task-clone kit revision \d+\n/, "")
    .replace(/  \/\/ A builder that waits for its own pull request[\s\S]*?\n  }\n\n(?=  async function cloneCommand)/, "")
    .replace("await builderResult(s, reply)", "parseResult(reply)");
  assert.ok(!earlier.includes("builderResult"));
  assert.equal(patchEngine(earlier), current);
  assert.equal(patchEngine(current), current);
});
