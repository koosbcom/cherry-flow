// B1: live dispatcher files name no OpenBot path outside the explicit allowlist (spec R6).
// Installed in <NEWD>/test/no-openbot.test.mjs; CF_DISPATCHER_DIR overrides the root for kit tests.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, lstatSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = process.env.CF_DISPATCHER_DIR || dirname(dirname(fileURLToPath(import.meta.url)));

const SINGLE_FILES = ["dispatcher.mjs", "card-tokens.mjs", "install.sh", "README.md", "config.json"];
const SUBDIRS = ["lib", "prompts", "bin"];

function walkDir(dir, out) {
  if (!existsSync(dir)) return;
  for (const name of readdirSync(dir).sort()) {
    const full = join(dir, name);
    const st = lstatSync(full);
    if (st.isDirectory()) walkDir(full, out);
    else if (st.isFile() || st.isSymbolicLink()) out.push(full);
  }
}

function collectFiles() {
  const files = [];
  for (const name of SINGLE_FILES) {
    const full = join(ROOT, name);
    if (existsSync(full)) files.push(full);
  }
  if (existsSync(ROOT)) {
    for (const name of readdirSync(ROOT).sort()) {
      if (name.endsWith(".plist")) {
        const full = join(ROOT, name);
        if (lstatSync(full).isFile()) files.push(full);
      }
    }
  }
  for (const sub of SUBDIRS) walkDir(join(ROOT, sub), files);
  return files;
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

function isAllowed(rel, line, hasKeychain) {
  if (line.includes("~/OpenBot/Shared/")) return true;
  if (hasKeychain) {
    if (rel === "config.json" && /^\s*"service"\s*:\s*"openbot-dispatcher"\s*,?\s*$/.test(line)) return true;
    if (
      rel === "install.sh" &&
      !/^\s*#/.test(line) &&
      /\bsecurity\s+find-generic-password\b.*-s\s+["']?openbot-dispatcher["']?/.test(line) &&
      !/openbot/i.test(line.replace(/openbot-dispatcher/g, ""))
    ) {
      return true;
    }
  }
  return false;
}

test("B1 live dispatcher files name no OpenBot path", () => {
  const files = collectFiles();
  assert.ok(files.length > 0, `no dispatcher files found under ${ROOT}`);
  const hasKeychain = configHasKeychain();
  const hits = [];

  for (const full of files) {
    const rel = relative(ROOT, full);
    const lines = readFileSync(full, "utf8").split("\n");
    for (let i = 0; i < lines.length; i++) {
      if (/openbot/i.test(lines[i]) && !isAllowed(rel, lines[i], hasKeychain)) {
        hits.push(`${rel}:${i + 1}: ${lines[i].trim()}`);
      }
    }
  }

  assert.equal(hits.length, 0, `OpenBot references found:\n${hits.join("\n")}`);
});
