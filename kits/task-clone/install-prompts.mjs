#!/usr/bin/env node
import { createHash } from "node:crypto";
import { lstatSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const originalHashes = {
  "builder.md": "9863c4a3c6cfa2ecfc793603b135b626e0e4dd7205403b185798e857d0c985bd",
  "existingPr.md": "5bb476ca2bdea2d12b2ddadc8564baa21bbfd85a4052b45847c2a690aef77ef8",
  "verifier.md": "0bd7827971f21df852d2e63f60bcdf294a1aca48bbbffe708c998ce63bc3c8da",
  "verifierRecheck.md": "9c430c344a35e641b375eb7a1486e93e1d6c1b93d4d78a9a89b8d1a085fbd5ac",
  "stage.md": "4d624df916fea084844bcb5b7b28183f3d23db172865672407baeecb014a4979",
};

// Prompts an earlier kit installed. Such a file is upgraded in place; its backup keeps the original.
const previousKitHashes = {
  "builder.md": ["fd75a9f4f9651313f294a2dc956caab9d55062c6a33ae3d89c0f4a4df325693c",
    "dc2267ab1299de94e14bc1cc7e71ca23f6b310ff481b8d2bb608602ba75f20ff"],
  "verifier.md": ["567124a7ea2a2caa9a06d8b407ff7e8efb48675a15fe808948448467cf7f7681",
    "c3440846d615783c05942d4bc9f2b20b9781c7405c7c06587b06f8af2c7c6e35"],
  "verifierRecheck.md": ["7ce77fbaa934a1ef826f15242f2b25e5b58a40675a35b725750a20a2425ee343",
    "4f2b0ca787ebfbc65b047a75f9121089b656dccd8c2636cb7e2769597a513213"],
  "stage.md": ["8e3303704ae1aaac375c34925f5dc8893a5c736d33fd4f0f40f6f65b3613439d",
    "0ef1761422aa924041e1556eceb1c8222a361062368ef0dfc6a13f0b65db28d7"],
};

const digest = (contents) => createHash("sha256").update(contents).digest("hex");

function readPrompt(path, { optional = false } = {}) {
  const info = lstatSync(path, { throwIfNoEntry: !optional });
  if (!info) return null;
  if (!info.isFile()) throw new Error(`Expected a regular prompt file at ${path}`);
  return { contents: readFileSync(path), mode: info.mode & 0o777 };
}

function checkPrompt(folder, name, originalHash) {
  const path = join(folder, name);
  const backupPath = path + ".before-task-clone";
  const original = readPrompt(path);
  const replacement = readFileSync(new URL("prompts/" + name, import.meta.url));
  const installed = original.contents.equals(replacement);
  const earlierKit = !installed && (previousKitHashes[name] ?? []).includes(digest(original.contents));
  if (!installed && !earlierKit && digest(original.contents) !== originalHash) {
    throw new Error(`${name} does not match the task-clone anchor (original SHA-256)`);
  }
  const backup = readPrompt(backupPath, { optional: true });
  if (backup && digest(backup.contents) !== originalHash) {
    throw new Error(`${name}.before-task-clone does not match the task-clone anchor (original SHA-256)`);
  }
  if (earlierKit && !backup) {
    throw new Error(`${name} comes from an earlier task-clone kit but ${name}.before-task-clone is missing`);
  }
  return { path, backupPath, original, replacement, installed, backup };
}

function applyPrompts(pending) {
  // Save every original before replacing any prompt.
  for (const { backup, backupPath, original } of pending) {
    if (!backup) writeFileSync(backupPath, original.contents, { mode: original.mode, flag: "wx" });
  }
  for (const { path, original, replacement } of pending) {
    const staged = path + ".task-clone." + process.pid + ".tmp";
    writeFileSync(staged, replacement, { mode: original.mode, flag: "wx" });
    try { renameSync(staged, path); }
    finally { rmSync(staged, { force: true }); }
  }
}

function main([mode, folder, ...extra]) {
  if (!["check", "apply"].includes(mode) || !folder || extra.length) {
    throw new Error("usage: node install-prompts.mjs check|apply <dispatcher/prompts>");
  }
  const prompts = Object.entries(originalHashes).map(([name, hash]) => checkPrompt(folder, name, hash));
  if (mode === "apply") applyPrompts(prompts.filter(({ installed }) => !installed));
}

try { main(process.argv.slice(2)); }
catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
