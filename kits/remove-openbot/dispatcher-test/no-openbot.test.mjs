// B1: live dispatcher files name no OpenBot path outside the explicit allowlist (spec R6).
// Installed in <NEWD>/test/no-openbot.test.mjs; CF_DISPATCHER_DIR overrides the root for kit tests.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, lstatSync, readdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = process.env.CF_DISPATCHER_DIR || dirname(dirname(fileURLToPath(import.meta.url)));

const SINGLE_FILES = ["dispatcher.mjs", "card-tokens.mjs", "install.sh", "README.md", "config.json"];
const SUBDIRS = ["lib", "prompts", "bin"];
const NEW_PLIST_RE = /^com\.[^/]+\.cherry-flow-dispatcher\.plist$/;
const KEYCHAIN_LOOP_START = /\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+(?:trello-key\s+trello-token|trello-token\s+trello-key)\s*;\s*do\b/;
const KEYCHAIN_LOOP_END = /(?:^|[;\s])done(?:\s|$|;|#)/;
const SECURITY_EXACT_SERVICE = /\bsecurity\s+find-generic-password\b[^#\n]*\s-s\s+(?:"openbot-dispatcher"|'openbot-dispatcher'|openbot-dispatcher)(?=\s|$|;|&|\|)/;

function walkDir(dir, out, errors) {
  if (!existsSync(dir)) return;
  for (const name of readdirSync(dir).sort()) {
    const full = join(dir, name);
    const lst = lstatSync(full);
    if (lst.isSymbolicLink()) {
      if (!existsSync(full)) {
        errors.push(`${relative(ROOT, full)}: broken symlink`);
        continue;
      }
      const st = statSync(full);
      if (st.isDirectory()) walkDir(full, out, errors);
      else if (st.isFile()) out.push(full);
    } else if (lst.isDirectory()) {
      walkDir(full, out, errors);
    } else if (lst.isFile()) {
      out.push(full);
    }
  }
}

function collectFiles() {
  const files = [];
  const plists = [];
  const errors = [];

  for (const name of SINGLE_FILES) {
    const full = join(ROOT, name);
    let lst;
    try { lst = lstatSync(full); } catch { continue; }
    if (lst.isSymbolicLink() && !existsSync(full)) {
      errors.push(`${name}: broken symlink`);
    } else if (existsSync(full) && statSync(full).isFile()) {
      files.push(full);
    }
  }

  if (existsSync(ROOT)) {
    for (const name of readdirSync(ROOT).sort()) {
      if (!name.endsWith(".plist")) continue;
      const full = join(ROOT, name);
      const lst = lstatSync(full);
      if (lst.isSymbolicLink() && !existsSync(full)) {
        errors.push(`${name}: broken symlink`);
      } else if (existsSync(full) && statSync(full).isFile()) {
        files.push(full);
        plists.push(name);
      }
    }
  }

  for (const sub of SUBDIRS) walkDir(join(ROOT, sub), files, errors);
  return { files, plists, errors };
}

function configHasKeychain() {
  const cfgPath = join(ROOT, "config.json");
  if (!existsSync(cfgPath)) return false;
  try {
    const cfg = JSON.parse(readFileSync(cfgPath, "utf8"));
    return Boolean(cfg && typeof cfg === "object" && Object.prototype.hasOwnProperty.call(cfg, "keychain") && cfg.keychain != null);
  } catch {
    return false;
  }
}

// Returns the set of 0-based line indices in install.sh that are allowed Trello keychain security calls.
function allowedInstallSecurityLines(lines) {
  const allowed = new Set();
  let loopVar = null;
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const trimmed = line.trim();
    if (!trimmed.startsWith("#")) {
      const m = line.match(KEYCHAIN_LOOP_START);
      if (m) loopVar = m[1];
    }
    if (loopVar !== null) {
      if (!trimmed.startsWith("#") && SECURITY_EXACT_SERVICE.test(line)) {
        const varRef = new RegExp(`-a\\s+(?:"\\$${loopVar}"|"\\$\\{${loopVar}\\}"|\\$${loopVar}|\\$\\{${loopVar}\\})(?=\\s|$|;|&|\\|)`);
        const withoutService = line.replace(
          /(\s-s\s+)(?:"openbot-dispatcher"|'openbot-dispatcher'|openbot-dispatcher)(?=\s|$|;|&|\|)/,
          "$1",
        );
        if (varRef.test(line) && !/openbot/i.test(withoutService)) {
          allowed.add(i);
        }
      }
      if (!trimmed.startsWith("#") && KEYCHAIN_LOOP_END.test(line)) {
        loopVar = null;
      }
    }
  }
  return allowed;
}

function isAllowed(rel, line, lineIdx, hasKeychain, installAllowed) {
  if (line.includes("~/OpenBot/Shared/")) return true;
  if (hasKeychain) {
    if (rel === "config.json" && /^\s*"service"\s*:\s*"openbot-dispatcher"\s*,?\s*$/.test(line)) return true;
    if (rel === "install.sh" && installAllowed.has(lineIdx)) return true;
  }
  return false;
}

test("B1 live dispatcher files name no OpenBot path", () => {
  const { files, plists, errors } = collectFiles();
  assert.ok(files.length > 0, `no dispatcher files found under ${ROOT}`);
  const hasKeychain = configHasKeychain();
  const hits = [...errors];

  for (const full of files) {
    const rel = relative(ROOT, full);
    const lines = readFileSync(full, "utf8").split("\n");
    const installAllowed = rel === "install.sh" && hasKeychain ? allowedInstallSecurityLines(lines) : new Set();
    for (let i = 0; i < lines.length; i++) {
      if (/openbot/i.test(lines[i]) && !isAllowed(rel, lines[i], i, hasKeychain, installAllowed)) {
        hits.push(`${rel}:${i + 1}: ${lines[i].trim()}`);
      }
    }
  }

  if (!plists.some((name) => NEW_PLIST_RE.test(name))) {
    hits.push("missing expected plist template (com.<user>.cherry-flow-dispatcher.plist)");
  }

  assert.equal(hits.length, 0, `OpenBot references or missing plist found:\n${hits.join("\n")}`);
});
