// Invented stand-in for the dispatcher's lib/core.mjs: the pure helpers the fixture engine needs. expandHome is the live line.
export function repoOf(desc = "") {
  const m = /^Repo:\s*([\w.-]+\/[\w.-]+)/m.exec(desc);
  return m ? m[1] : null;
}

// "[Acme] Title" belongs to the business "acme" when that business is in the config's wip.
export function businessOf(title = "", businesses = []) {
  const m = /^\s*\[([^\]\n]+)\]/.exec(title || "");
  if (!m) return null;
  const name = m[1].trim().toLowerCase();
  return businesses.find((b) => b.toLowerCase() === name) ?? null;
}

export function fill(template, vars) {
  return template.replace(/\{\{(\w+)\}\}/g, (_, k) => (vars[k] ?? ""));
}

export function parseResult(text = "") {
  const last = String(text).trim().split("\n").at(-1) || "";
  const pr = /^RESULT: PR <?(https:\/\/github\.com\/\S+?)>?$/.exec(last);
  return pr ? { kind: "pr", url: pr[1] } : { kind: "none" };
}

export const expandHome = (p = "", home = process.env.HOME || "") => (p.startsWith("~/") ? home + p.slice(1) : p);
