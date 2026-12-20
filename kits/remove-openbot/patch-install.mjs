#!/usr/bin/env node
// Patches the dispatcher's install.sh, README.md and dispatcher.mjs for Cherry Flow's folder, by exact anchors only,
// and writes the launchd template for the new label from the old one.
//   patch-install.mjs check <dir> --label <new> --old-label <old>   checks every anchor, writes nothing
//   patch-install.mjs apply <dir> --label <new> --old-label <old>   writes all files or none, then deletes the old template
// check and apply print one stderr line per failure and exit 1; the dispatcher reads those lines, so they stay English.
// The kit's backup keeps the old files; this script has no undo of its own.
import { chmodSync, copyFileSync, existsSync, readdirSync, readFileSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const NEWD = `$HOME/Library/Application Support/Cherry Flow/dispatcher`;

const I1 = /^# Run on .*: bash ~\/OpenBot\/scripts\/dispatcher\/install\.sh \[check\|dry\|live\|stop\]$/;
const I1_NEW = `# Run on the Mac: bash "${NEWD}/install.sh" [check|dry|live|stop]`;
const I2 = `D="$HOME/OpenBot/scripts/dispatcher"; cd "$D"`;
const I2_NEW = `D="${NEWD}"; cd "$D"`;
const I3 = (old) => `PL="$HOME/Library/LaunchAgents/${old}.plist"`;
const I4_START = `         sed -e "s#__NODE__#$NODE#" -e "s#__PATH__#`;
const I4_END = (old) => ` ${old}.plist > "$PL"`;
const I5 = `         launchctl bootout "gui/$(id -u)" "$PL" 2>/dev/null || true`;
const I6 = `         launchctl bootstrap "gui/$(id -u)" "$PL"; echo "dispatcher running; log: tail -f $D/events.jsonl" ;;`;
const I7 = `  stop)  launchctl bootout "gui/$(id -u)" "$PL" && echo stopped ;;`;
const I8 = `check() {`;
const PATH_ARG = /-e "s#__PATH__#(.*?)#" /;

const LAUNCHD = [
  `# launchctl is always called with the label, never with the bare gui/<uid> domain (that empties the domain).`,
  `DOMAIN="gui/$(id -u)"`,
  `# Tests may shorten the wait; it never goes past 90 s. Only 1 to 90 is taken, checked as text before any`,
  `# arithmetic, so a huge number cannot overflow past the cap.`,
  `WAIT_S="\${CF_DISPATCHER_WAIT_S:-90}"`,
  `[[ "$WAIT_S" =~ ^[1-9][0-9]?$ ]] || WAIT_S=90`,
  `[[ "$WAIT_S" =~ ^[0-9]+$ ]] && (( WAIT_S <= 90 )) || WAIT_S=90`,
  ``,
  `# Fills the template with plain text, escaped for XML: no sed, so a & # or \\ in a path reaches the plist as it is.`,
  `RENDER='const fs=require("fs"),[t,...v]=process.argv.slice(1),x=(s)=>s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");let o=fs.readFileSync(t,"utf8");["__NODE__","__PATH__","__DIR__"].forEach((k,i)=>{o=o.split(k).join(x(v[i]))});process.stdout.write(o)'`,
  ``,
  `# bootout can return while the job is still registered (a job may take up to 60 s to exit), and a bootstrap`,
  `# then fails with error 5 or 37. STOP_JOB boots the job out by label, then polls launchctl print once a second`,
  `# until it says 113 (gone). The deadline is WAIT_S seconds from its start on a monotonic clock; each launchctl call`,
  `# is cut off at the deadline with SIGKILL (a launchctl that ignores SIGTERM cannot hold the wait open), a 113 after`,
  `# it does not count, and the first print always runs.`,
  `# Exit 0: gone. 1: still there at the deadline. 2: bootout failed and the label is still there.`,
  `STOP_JOB='const {spawnSync}=require("child_process");const [t,w]=process.argv.slice(1);const end=performance.now()+Number(w)*1000-200;const left=()=>end-performance.now();const run=(a)=>spawnSync("launchctl",a,{stdio:"ignore",killSignal:"SIGKILL",timeout:Math.max(1,Math.floor(left()))});const gone=()=>{const r=run(["print",t]);return r.status===113&&left()>0};const sleep=(ms)=>Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,ms);if(run(["bootout",t]).status!==0)process.exit(gone()?0:2);for(;;){if(gone())process.exit(0);const l=left();if(l<=50)process.exit(1);sleep(Math.min(1000,l-50))}'`,
  ``,
  `stop_job() {`,
  `  local rc=0`,
  `  "$NODE" -e "$STOP_JOB" "$DOMAIN/$LABEL" "$WAIT_S" || rc=$?`,
  `  case $rc in`,
  `    0) return 0 ;;`,
  `    2) echo "bootout $LABEL failed" >&2; return 1 ;;`,
  `    *) echo "$LABEL still loaded after $WAIT_S s" >&2; return 1 ;;`,
  `  esac`,
  `}`,
];
const LIVE_START = [
  `         stop_job || exit 1`,
  `         launchctl enable "$DOMAIN/$LABEL" || exit 1`,
  `         launchctl bootstrap "$DOMAIN" "$PL" || exit 1; echo "dispatcher running; log: tail -f \\"$D/events.jsonl\\"" ;;`,
];
const STOP = `  stop)  stop_job && echo stopped ;;`;

const R1 = `# OpenBot dispatcher`;
const R1_NEW = `# Cherry Flow dispatcher`;
const R2 = "Keychain (service `openbot-dispatcher`, accounts";
const R2_NEW = "Keychain (service from `config.json` `keychain.service`, accounts";
const R3 = "Commands: `bash install.sh check | dry | live | stop`. Tests: `node --test test/*.test.mjs`.";
const R3_NEW = `Commands: \`bash "${NEWD}/install.sh" check | dry | live | stop\`. Tests: \`cd "${NEWD}" && node --test test/*.test.mjs\`.`;
// The only OpenBot folder the dispatcher's files may still name (a team's shared notes).
const SHARED = "~/OpenBot/Shared/";

const M1 = "// OpenBot dispatcher:";
const M1_NEW = "// Cherry Flow dispatcher:";

const prefix = (anchor) => anchor.trim().slice(0, 60);

/// Collects anchor failures as "<file> <id> missing: ..." lines; `one` returns the single matching index or undefined.
function finder(file, lines, failures) {
  const where = (pred) => lines.reduce((acc, l, i) => (pred(l) ? [...acc, i] : acc), []);
  return (id, shown, pred) => {
    const hits = where(pred);
    if (hits.length === 1) return hits[0];
    failures.push(hits.length === 0 ? `${file} ${id} missing: ${prefix(shown)}` : `${file} ${id} found ${hits.length} times, expected 1`);
    return undefined;
  };
}

function patchInstall(text, label, old, failures) {
  const lines = text.split("\n");
  const one = finder("install.sh", lines, failures);
  if (lines[1] === undefined || !I1.test(lines[1])) failures.push(`install.sh I1 missing: line 2 ${prefix("# Run on ...: bash ~/OpenBot/scripts/dispatcher/install.sh")}`);
  const at = {
    I2: one("I2", I2, (l) => l === I2),
    I3: one("I3", I3(old), (l) => l === I3(old)),
    I4: one("I4", I4_START, (l) => l.startsWith(I4_START) && l.endsWith(I4_END(old)) && PATH_ARG.test(l)),
    I5: one("I5", I5, (l) => l === I5),
    I6: one("I6", I6, (l) => l === I6),
    I7: one("I7", I7, (l) => l === I7),
    I8: one("I8", I8, (l) => l === I8),
  };
  if (at.I5 !== undefined && at.I6 !== undefined && at.I6 !== at.I5 + 1) failures.push("install.sh I6 not right after I5");
  if (failures.length) return undefined;
  const out = [];
  lines.forEach((l, i) => {
    if (i === 1) out.push(I1_NEW);
    else if (i === at.I2) out.push(I2_NEW);
    else if (i === at.I3) out.push(`LABEL="${label}"`, `PL="$HOME/Library/LaunchAgents/$LABEL.plist"`);
    else if (i === at.I4) out.push(`         "$NODE" -e "$RENDER" "$LABEL.plist" "$NODE" "${l.match(PATH_ARG)[1]}" "$D" > "$PL" || exit 1`);
    else if (i === at.I5) out.push(...LIVE_START);
    else if (i === at.I6) { /* folded into LIVE_START */ }
    else if (i === at.I7) out.push(STOP);
    else if (i === at.I8) out.push(...LAUNCHD, ``, l);  // before check(), so check() and everything after it read as before
    else out.push(l);
  });
  return out.join("\n");
}

/// The old template with the new label and its folder replaced by __DIR__; every other byte stays.
function newTemplate(text, label, old, failures) {
  const file = `${old}.plist`;
  const labelLine = `<key>Label</key><string>${old}</string>`;
  const count = (s) => text.split(s).length - 1;
  if (count(labelLine) !== 1) failures.push(`${file} P1 ${count(labelLine) ? `found ${count(labelLine)} times, expected 1` : `missing: ${prefix(labelLine)}`}`);
  const wd = [...text.matchAll(/<key>WorkingDirectory<\/key><string>([^<]+)<\/string>/g)];
  if (wd.length !== 1) failures.push(`${file} P2 ${wd.length ? `found ${wd.length} times, expected 1` : "missing: <key>WorkingDirectory</key><string>"}`);
  if (failures.length) return undefined;
  const oldDir = wd[0][1];
  if (!oldDir.startsWith("/")) { failures.push(`${file} P2 WorkingDirectory is not an absolute path`); return undefined; }
  const out = text.replace(labelLine, `<key>Label</key><string>${label}</string>`)
    .split(`>${oldDir}/`).join(">__DIR__/")
    .split(`>${oldDir}<`).join(">__DIR__<");
  if (out.includes(oldDir)) failures.push(`${file} P2 the old folder is still named after the swap`);
  const args = out.match(/<key>ProgramArguments<\/key>\s*<array>\s*<string>[^<]*<\/string>\s*<string>([^<]*)<\/string>/);
  if (!args || args[1] !== "__DIR__/dispatcher.mjs") failures.push(`${file} P3 ProgramArguments[1] is not <folder>/dispatcher.mjs`);
  for (const key of ["StandardOutPath", "StandardErrorPath"]) {
    if (!new RegExp(`<key>${key}</key><string>__DIR__/[^<]+</string>`).test(out)) failures.push(`${file} P4 ${key} is not under the folder`);
  }
  return failures.length ? undefined : out;
}

function patchReadme(text, failures) {
  const lines = text.split("\n");
  const one = finder("README.md", lines, failures);
  if (lines[0] !== R1) failures.push(`README.md R1 missing: line 1 ${R1}`);
  const r2 = one("R2", R2, (l) => l.includes(R2));
  const r3 = one("R3", R3, (l) => l === R3);
  if (failures.length) return undefined;
  const out = lines.map((l, i) => (i === 0 ? R1_NEW : i === r2 ? l.replace(R2, R2_NEW) : i === r3 ? R3_NEW : l));
  out.forEach((l, i) => { if (/openbot/i.test(l) && !l.includes(SHARED)) failures.push(`README.md:${i + 1} still names OpenBot after the patch`); });
  return failures.length ? undefined : out.join("\n");
}

function patchMain(text, failures) {
  const lines = text.split("\n");
  if (lines[1] === undefined || !lines[1].startsWith(M1)) { failures.push(`dispatcher.mjs M1 missing: line 2 ${M1}`); return undefined; }
  lines[1] = M1_NEW + lines[1].slice(M1.length);
  return lines.join("\n");
}

// Written beside the target, then renamed: each file is either whole and old or whole and new.
function put(path, text, modeFrom) {
  const tmp = `${path}.cf486-tmp`;
  writeFileSync(tmp, text);
  chmodSync(tmp, statSync(modeFrom).mode & 0o7777);
  renameSync(tmp, path);
}

function fail(lines) {
  for (const l of lines) process.stderr.write(l + "\n");
  process.exit(1);
}

function main(argv) {
  const [verb, dir] = argv;
  const opt = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
  const label = opt("--label");
  const old = opt("--old-label");
  const usage = "usage: patch-install.mjs check|apply <dir> --label <new> --old-label <old>";
  if (!["check", "apply"].includes(verb) || !dir || dir.startsWith("--") || !label || !old) fail([usage]);
  for (const l of [label, old]) if (!/^[A-Za-z0-9._-]+$/.test(l)) fail([`not a launchd label: ${l}`]);
  if (label === old) fail(["--label and --old-label are the same"]);

  if (!existsSync(dir) || !statSync(dir).isDirectory()) fail([`${dir} is not a directory`]);
  const files = { install: "install.sh", template: `${old}.plist`, readme: "README.md", main: "dispatcher.mjs" };
  // Every file is checked before any is read. The old template is checked after "already patched", since apply removes it.
  const missingIn = (names) => names.filter((f) => !existsSync(join(dir, f)));
  const missing = missingIn([files.install, files.readme, files.main]);
  if (missing.length) fail(missing.map((f) => `${f} not found in ${dir}`));
  const failures = [];
  const text = (k) => readFileSync(join(dir, files[k]), "utf8");
  // install.sh is written last, so it alone says the patch is done; a new template left by a failed run is rewritten.
  if (existsSync(join(dir, files.install)) && text("install").includes("Cherry Flow/dispatcher")) {
    fail(["already patched (the Cherry Flow folder in install.sh present)"]);
  }
  if (missingIn([files.template]).length) fail([`${files.template} not found in ${dir}`]);
  const leftovers = readdirSync(dir).filter((n) => n.endsWith(".cf486-orig"));
  if (leftovers.length) fail(leftovers.map((n) => `an earlier apply stopped halfway: rename ${n} back to ${n.slice(0, -".cf486-orig".length)} first`));

  const next = {
    install: patchInstall(text("install"), label, old, failures),
    template: newTemplate(text("template"), label, old, failures),
    readme: patchReadme(text("readme"), failures),
    main: patchMain(text("main"), failures),
  };
  if (failures.length) fail(failures);
  if (verb === "check") {
    console.log(`install.sh, ${files.template}, README.md and dispatcher.mjs anchors found once each in ${dir}`);
    return;
  }
  // The new template first and install.sh last. Every file this run replaces (the new template too, when it is
  // already there) is first copied to <file>.cf486-orig; on any failure those copies are renamed back, which works
  // whatever the file's mode, and a new template this run made is removed.
  const newPlist = join(dir, `${label}.plist`);
  const touched = [...Object.values(files).map((f) => join(dir, f)), ...(existsSync(newPlist) ? [newPlist] : [])];
  const orig = (p) => `${p}.cf486-orig`;
  const saved = [];
  const restore = () => {
    const left = [];
    for (const p of saved) { try { renameSync(orig(p), p); } catch (e) { left.push(`could not put back ${p}: ${e.message} (the original is ${orig(p)})`); } }
    if (!touched.includes(newPlist)) rmSync(newPlist, { force: true });
    for (const p of [...touched, newPlist]) { try { rmSync(`${p}.cf486-tmp`, { force: true }); } catch { /* a directory in the way stays */ } }
    return left;
  };
  try {
    for (const p of touched) { copyFileSync(p, orig(p)); chmodSync(orig(p), statSync(p).mode & 0o7777); saved.push(p); }
    put(newPlist, next.template, join(dir, files.template));
    put(join(dir, files.readme), next.readme, join(dir, files.readme));
    put(join(dir, files.main), next.main, join(dir, files.main));
    put(join(dir, files.install), next.install, join(dir, files.install));
    unlinkSync(join(dir, files.template));
  } catch (e) {
    fail([`apply failed, every file put back: ${e.message}`, ...restore()]);
  }
  for (const p of saved) rmSync(orig(p), { force: true });
  console.log(`patched ${dir}: install.sh, README.md, dispatcher.mjs, ${label}.plist (old template removed)`);
}

main(process.argv.slice(2));
