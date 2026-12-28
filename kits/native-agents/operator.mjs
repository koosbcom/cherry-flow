// The Operator's pure parts: the rule, the prompt, the strict reading of the agent's output, the card texts and the
// runs file. The contract is in kits/native-agents/README.md ("Operator"); the dispatcher wires this into decide().
import { appendFileSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, readSync, renameSync, statSync,
  unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export const OPERATOR_CATEGORIES = Object.freeze({
  product: "what the product does, its text and its scope",
  cost: "money, paid services and quotas",
  security: "access, secrets and security limits",
  data: "production data, migrations that drop data, and privacy",
  "review-findings": "an answer that drops a review finding (drop F<n>) is only a recommendation, never an answer",
  unsure: "you are not sure the question is technical",
});

export const RUN_DAYS = 90;
const DAY = 24 * 60 * 60 * 1000;
const DROP = /\bdrop\s+F\d+/i;

// ---- Rule ----

const normalize = (name) => String(name ?? "").trim().toLowerCase();
const businessKey = (name) => normalize(name).replace(/\s+/g, " ");

function readObject(path) {
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch { /* A missing or broken file leaves the Operator off. */ }
}

// Same matching as projectFor in kits/feature-auto-merge/featureMerge.mjs.
function projectFor(repo, business, rules, projects) {
  const settings = new Map(Object.entries(projects).map(([name, entry]) => [normalize(name), entry?.step9]));
  const names = new Map([...Object.keys(projects), ...Object.keys(rules)].map((name) => [normalize(name), name]));
  const added = [...names.values()].filter((name) =>
    Object.keys(settings.get(normalize(name))?.added?.repos ?? {}).some((key) => normalize(key) === normalize(repo)));
  if (added.length) return added.length === 1 ? added[0] : undefined;

  const key = businessKey(business);
  if (!key) return;
  const matches = [...names.values()].filter((name) => {
    const saved = settings.get(normalize(name))?.business;
    if (saved) return businessKey(saved) === key;
    return normalize(name) === key || normalize(name) === key + "s";
  });
  return matches.length === 1 ? matches[0] : undefined;
}

/** True only when the repo's project has `operator: true` in project-rules.json, read on every call. */
export function operatorOn({ support, repo, business }) {
  const rules = readObject(join(support, "project-rules.json"));
  if (!rules) return false;
  const projects = readObject(join(support, "projects.json"))?.projects ?? {};
  const project = projectFor(repo, business, rules, projects);
  if (!project) return false;
  const key = Object.keys(rules).find((name) => normalize(name) === normalize(project));
  return key !== undefined && rules[key]?.operator === true;
}

// ---- Prompt ----

const list = (items) => {
  const lines = (Array.isArray(items) ? items : items ? [items] : []).map((item) => String(item).trim()).filter(Boolean);
  return lines.length ? lines.map((line) => `- ${line}`).join("\n") : "- none";
};

/** The Operator's prompt: evidence required, the owner's categories, escalate when in doubt, and the closed output. */
export function operatorPrompt({ ask, kind, findings, decisions }) {
  const categories = Object.entries(OPERATOR_CATEGORIES).map(([name, text]) => `- ${name}: ${text}`).join("\n");
  return `You are the Operator. A card's agent asked a question${kind ? ` (${kind})` : ""}. Answer it only if it is technical and you can prove the answer; otherwise escalate it to the owner.

Question:
${String(ask ?? "").trim()}

Review findings on the card:
${list(findings)}

Decisions already made for this project:
${list(decisions)}

Rules:
- Read the repo before you decide. Every answer needs evidence you quote: file:line, a command and its output, a PR, or a decision above.
- These categories are always the owner's; escalate them:
${categories}
- Locked tests, production, releases, merges to main, stage approvals and discarding cards are the owner's too; escalate them under the closest category.
- Never drop a review finding (drop F<n>) yourself: escalate it as review-findings with your recommendation.
- In doubt, escalate with a recommendation.

End your reply with exactly one of these two forms and nothing after it.

DECISION: <answer, one line>
EVIDENCE:
- <file:line, command and output, PR or decision>

or

ESCALATE: <question for the owner, one line>
CATEGORY: <${Object.keys(OPERATOR_CATEGORIES).join(" | ")}>
EVIDENCE:
- <what you found, optional section>
RECOMMENDATION: <what you would do>
OPTIONS:
- <option>
SPLIT: <proposal to split the card, optional line>
`;
}

// ---- Output ----

const unsure = (question, reason) => ({
  kind: "escalate", question, category: "unsure", recommendation: null, options: [], split: null, evidence: [], reason,
});

// `- item` lines from index i; returns [items, next index].
function items(lines, i) {
  const out = [];
  while (i < lines.length && /^- \S/.test(lines[i])) out.push(lines[i++].slice(2).trim());
  return [out, i];
}

function value(line, label) {
  if (!line?.startsWith(label)) return null;
  const text = line.slice(label.length).trim();
  return text || null;
}

function decision(lines) {
  const answer = value(lines[0], "DECISION:");
  if (!answer || lines[1] !== "EVIDENCE:") return null;
  const [evidence, end] = items(lines, 2);
  if (!evidence.length || end !== lines.length) return null;
  return { kind: "answer", answer, evidence };
}

function escalation(lines) {
  const question = value(lines[0], "ESCALATE:");
  const category = value(lines[1], "CATEGORY:");
  if (!question || !Object.hasOwn(OPERATOR_CATEGORIES, category ?? "")) return null;
  let i = 2;
  let evidence = [];
  if (lines[i] === "EVIDENCE:") {
    [evidence, i] = items(lines, i + 1);
    if (!evidence.length) return null;
  }
  const recommendation = value(lines[i++], "RECOMMENDATION:");
  if (!recommendation || lines[i++] !== "OPTIONS:") return null;
  const [options, next] = items(lines, i);
  if (!options.length) return null;
  i = next;
  let split = null;
  if (i < lines.length) {
    split = value(lines[i++], "SPLIT:");
    if (!split) return null;
  }
  if (i !== lines.length) return null;
  return { kind: "escalate", question, category, recommendation, options, split, evidence };
}

/**
 * Reads the agent's final form strictly. Anything outside it escalates as `unsure` without a recommendation, and an
 * answer that drops a review finding escalates as `review-findings` with that answer as the recommendation.
 * `ask` is the original question, used as the question of those escalations.
 */
export function parseOperator(text, ask = "The Operator could not answer this question.") {
  const lines = String(text ?? "").replace(/\r\n?/g, "\n").trim().split("\n").map((line) => line.trimEnd());
  const start = lines.findLastIndex((line) => line.startsWith("DECISION:") || line.startsWith("ESCALATE:"));
  if (start < 0) return unsure(ask, "The Operator's output has no DECISION or ESCALATE form.");
  const block = lines.slice(start);
  const read = block[0].startsWith("DECISION:") ? decision(block) : escalation(block);
  if (!read) return unsure(ask, "The Operator's output is outside the closed format.");
  if (read.kind === "answer" && DROP.test(read.answer)) {
    return {
      kind: "escalate", question: ask, category: "review-findings", recommendation: read.answer,
      options: [read.answer, "Keep the review findings"], split: null, evidence: read.evidence,
      reason: "An answer that drops a review finding is only a recommendation.",
    };
  }
  return read;
}

// ---- Card texts ----

const oneLine = (text) => String(text ?? "").replace(/\s+/g, " ").trim();

/** Contract (c): the card comment for an answer. */
export function formatAnswer(r) {
  return [`Operator answer: ${oneLine(r.answer)}`, "Evidence:", ...r.evidence.map((e) => `- ${oneLine(e)}`)].join("\n");
}

/**
 * Contract (d): the ask to the owner. Sections without content are left out, so an `unsure` escalation without a
 * recommendation, options or evidence reaches the owner as a plain question, not as an Operator ask with buttons.
 */
export function formatEscalation(e) {
  const out = [`Operator escalated: ${oneLine(e.question)}`, `Why it is yours: ${e.category}`];
  if (e.evidence?.length) out.push("Evidence:", ...e.evidence.map((item) => `- ${oneLine(item)}`));
  if (e.recommendation) out.push(`Recommendation: ${oneLine(e.recommendation)}`);
  if (e.options?.length) out.push("Options:", ...e.options.map((option, i) => `${i + 1}. ${oneLine(option)}`));
  if (e.split) out.push(`Split: ${oneLine(e.split)}`);
  return out.join("\n");
}

// ---- Runs file ----

const runsFile = (support) => join(support, "operator", "runs.jsonl");

function endsWithNewline(path) {
  const size = statSync(path).size;
  if (size === 0) return true;
  const fd = openSync(path, "r");
  try {
    const byte = Buffer.alloc(1);
    readSync(fd, byte, 0, 1, size - 1);
    return byte[0] === 0x0a;
  } finally { closeSync(fd); }
}

/** Appends one run as one JSON line, keeping every earlier line. */
export function appendRun(support, record) {
  const file = runsFile(support);
  mkdirSync(join(support, "operator"), { recursive: true });
  // A half-written last line stays on its own line, so readers skip it and still read this one.
  const lead = existsSync(file) && !endsWithNewline(file) ? "\n" : "";
  appendFileSync(file, lead + JSON.stringify(record) + "\n", { mode: 0o600 });
}

const localDay = (date) =>
  `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;

/**
 * Drops lines whose `at` is more than 90 days before `now`, at most once per local day (the day is kept in
 * `operator/runs.pruned`). The file is replaced through a temporary file and a rename, so a failure leaves it whole.
 * Lines without a readable `at` are kept. Returns true when the file was rewritten.
 */
export function pruneRuns(support, now = new Date()) {
  const dir = join(support, "operator");
  const file = runsFile(support);
  const marker = join(dir, "runs.pruned");
  const today = localDay(now);
  try { if (readFileSync(marker, "utf8").trim() === today) return false; } catch { /* Never pruned yet. */ }

  let text;
  try { text = readFileSync(file, "utf8"); } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return false;
  }
  const cutoff = now.getTime() - RUN_DAYS * DAY;
  const lines = text.split("\n");
  if (lines.at(-1) === "") lines.pop();
  const kept = lines.filter((line) => {
    let at;
    try { at = Date.parse(JSON.parse(line)?.at); } catch { return true; }
    return !Number.isFinite(at) || at >= cutoff;
  });
  let rewrote = false;
  if (kept.length !== lines.length) {
    const tmp = `${file}.tmp-${process.pid}`;
    try {
      writeFileSync(tmp, kept.map((line) => line + "\n").join(""), { mode: 0o600 });
      renameSync(tmp, file);
    } catch (error) {
      try { unlinkSync(tmp); } catch { /* Already gone. */ }
      throw error;
    }
    rewrote = true;
  }
  writeFileSync(marker, today + "\n", { mode: 0o600 });
  return rewrote;
}
