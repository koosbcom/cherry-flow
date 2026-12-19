// The dispatcher's link to the cherry-risk CLI (CF-330). It keeps the risk comment of every open PR fresh,
// merges only when the CLI says so and only at the commit the CLI rated, and waits quietly while a PR is
// still getting there. Copied into the dispatcher's lib/ by the step-14 kit; the engine passes in the
// owner rule (autoMergeAllowed), so this file needs nothing from outside the kit.
// Text it writes (card lines, logs, the locks file) is read by the dispatcher, so it stays English.
import { execFile } from "node:child_process";
import { existsSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// Gates in a row that may answer eligible-waiting before Sergio is asked (decided 2026-12-16).
export const MAX_QUIET_WAITS = 6;
export const REFRESH_EVERY_MS = 5 * 60_000;
export const SCAN_REVERTS_EVERY_MS = 30 * 60_000;
export const FALLBACK_JUDGE = "claude:claude-sonnet-5-5";
export const LOCK_REASON = "Auto-merge is limited to one repo of this owner by the dispatcher's rule";
const DEFAULT_BIN = join(homedir(), "Applications", "Cherry Flow.app", "Contents", "MacOS", "cherry-risk");
// What the owner rule is asked about: the most permissive setting a repo could have.
const ASK_RULE = { autoMerge: true, level: "A" };

/// Runs a program and resolves with its exit code and output; never rejects on a non-zero exit.
function defaultRun(bin, args) {
  return new Promise((resolve) => {
    execFile(bin, args, { maxBuffer: 8 * 1024 * 1024 }, (err, stdout, stderr) => {
      const code = err ? (typeof err.code === "number" ? err.code : 1) : 0;
      resolve({ code, stdout: String(stdout ?? ""), stderr: String(stderr ?? err?.message ?? "") });
    });
  });
}

export function createRiskHook({ cfg = {}, gh, say, log = () => {}, rcOf, dir, autoMergeAllowed, run = defaultRun, now }) {
  const bin = cfg.cherryRisk || process.env.CHERRY_RISK_BIN || DEFAULT_BIN;
  const waits = new Map();        // PR url -> eligible-waiting gates in a row
  const refreshed = new Map();    // PR url -> {at, verifiedHead} of the last refresh
  let lastScan = -Infinity;
  let missingLogged = false;

  const rcFor = (s) => (rcOf ? rcOf(s) : cfg.repos?.[s.repo]) || {};
  const cardId = (card, s) => card?.id ?? s?.shortLink;

  function cliFound() {
    if (existsSync(bin)) return true;
    if (!missingLogged) {
      missingLogged = true;
      log({ event: "risk-cli-missing", bin, text: `cherry-risk not found at ${bin}; no risk comments and no auto-merge` });
    }
    return false;
  }

  function allowed(repo, rc) {
    if (typeof autoMergeAllowed !== "function") return false;
    try { return autoMergeAllowed(repo, { ...ASK_RULE }, rc) === true; } catch { return false; }
  }

  /// Calls cherry-risk and resolves with its JSON answer; rejects with the CLI's own error text.
  async function cli(args) {
    const { code, stdout, stderr } = await run(bin, args);
    let json;
    try { json = JSON.parse(stdout.trim().split("\n").pop() || ""); } catch { json = undefined; }
    if (code !== 0 || !json || json.error) {
      const why = json?.error || stderr.trim().split("\n")[0] || `exit ${code}`;
      throw new Error(`cherry-risk ${args[0]} failed: ${why}`);
    }
    return json;
  }

  function writeLocks() {
    if (typeof autoMergeAllowed !== "function") {
      log({ event: "risk-locks-skipped", text: "autoMergeAllowed not given; auto-merge-locks.json not written" });
      return;
    }
    const locks = {};
    for (const repo of Object.keys(cfg.repos || {})) {
      if (!allowed(repo, cfg.repos[repo])) locks[repo] = LOCK_REASON;
    }
    try {
      writeFileSync(join(dir, "auto-merge-locks.json"), JSON.stringify(locks, null, 2) + "\n");
    } catch (e) {
      log({ event: "risk-locks-failed", text: String(e?.message || e) });
    }
  }

  function kindOf(s) {
    if (typeof s.base === "string" && s.base.startsWith("feature/")) return "feature";
    if (s.stage) return "stage";
    if (s.promote) return "promote";
    return "task";
  }

  function cliArgs(card, s, rc = {}, mode = "refresh") {
    const args = [mode, "--dir", dir, "--card", String(cardId(card, s)), "--pr", s.pr, "--kind", kindOf(s)];
    const v = rc.verifier;
    if (v?.provider && v?.model) args.push("--judge", [v.provider, v.model, v.effort].filter(Boolean).join(":"));
    args.push("--fallback-judge", FALLBACK_JUDGE);
    if (rc.localPath) args.push("--worktree", `${rc.localPath}-dsp-${s.shortLink}`);
    if (s.verifiedHead) args.push("--verified-head", s.verifiedHead);
    if (mode === "gate") args.push("--allowed", String(allowed(s.repo, rc)));
    return args;
  }

  async function refresh(card, s) {
    refreshed.set(s.pr, { at: api.now(), verifiedHead: s.verifiedHead });
    try {
      return await cli(cliArgs(card, s, rcFor(s), "refresh"));
    } catch (e) {
      log({ event: "risk-refresh-failed", card: cardId(card, s), pr: s.pr, text: String(e?.message || e) });
      return undefined;
    }
  }

  // Accepts [{card, s}], [[card, s]] or {id: s}.
  function entries(cards) {
    if (!cards) return [];
    const list = Array.isArray(cards) ? cards
      : cards instanceof Map ? [...cards.entries()] : Object.entries(cards).map(([id, s]) => [{ id }, s]);
    return list.map((e) => (Array.isArray(e) ? { card: e[0], s: e[1] } : e.s ? e : { card: e, s: e }));
  }

  async function tick(cards) {
    if (!cliFound()) return;
    const list = entries(cards);
    for (const { card, s } of list) {
      if (!s?.pr || s.phase === "done" || s.phase === "stopped") continue;
      const last = refreshed.get(s.pr);
      const due = !last || api.now() - last.at >= REFRESH_EVERY_MS || last.verifiedHead !== s.verifiedHead;
      if (due) await refresh(card, s);
    }
    if (api.now() - lastScan >= SCAN_REVERTS_EVERY_MS) {
      lastScan = api.now();
      try {
        const { notices = [] } = await cli(["scan-reverts", "--dir", dir]);
        for (const n of notices) {
          const hit = list.find(({ card, s }) => card?.id === n.card || s?.shortLink === n.card);
          say(hit ? hit.card : { id: n.card }, n.text);
        }
      } catch (e) {
        log({ event: "risk-scan-reverts-failed", text: String(e?.message || e) });
      }
    }
  }

  /// The one place a merge happens, so a later async merge API can replace it.
  async function mergeAtHead(url, sha, method) {
    return gh.merge(url, sha, method);
  }

  function mergeShaOf(result, head) {
    if (typeof result === "string" && /^[0-9a-f]{7,40}$/i.test(result.trim())) return result.trim();
    return result?.mergeSha || result?.sha || result?.oid || head;
  }

  async function gateAndMerge(card, s, _pr) {
    if (!cliFound()) return { merged: false, askSuffix: "\nNot eligible: cherry-risk not found" };
    const rc = rcFor(s);
    let out;
    try {
      out = await cli(cliArgs(card, s, rc, "gate"));
    } catch (e) {
      waits.set(s.pr, 0);
      const why = String(e?.message || e);
      log({ event: "risk-gate-failed", card: cardId(card, s), pr: s.pr, text: why });
      return { merged: false, askSuffix: `\nNot eligible: ${why}` };
    }
    const cardText = out.cardText || "";

    if (out.action === "merge") {
      waits.set(s.pr, 0);
      const method = rc.mergeOnGreen ? "--merge" : rc.mergeMethod || "--squash";
      let result;
      try {
        result = await mergeAtHead(s.pr, out.head, method);
      } catch (e) {
        // GitHub refused (409 when the head moved): rate the PR again, never retry at a new sha.
        const why = String(e?.message || e).split("\n")[0].trim() || "unknown error";
        log({ event: "risk-merge-refused", card: cardId(card, s), pr: s.pr, head: out.head, text: why });
        await refresh(card, s);
        return { merged: false,
                 askSuffix: `\nNot eligible: merge refused by GitHub (${why}); head ${String(out.head).slice(0, 7)} no longer the rated commit` };
      }
      try {
        await cli(["merged", "--dir", dir, "--card", String(cardId(card, s)), "--pr", s.pr,
                   "--head", out.head, "--merge-sha", mergeShaOf(result, out.head)]);
      } catch (e) {
        log({ event: "risk-merged-failed", card: cardId(card, s), pr: s.pr, text: String(e?.message || e) });
      }
      return { merged: true, cardText };
    }

    if (out.action === "updatedBranch") {
      waits.set(s.pr, 0);
      say(card, `Branch updated from ${s.base} for auto-merge; re-verifying the new head.`);
      return { waiting: true };
    }

    if (out.decision === "eligible-waiting") {
      const n = (waits.get(s.pr) || 0) + 1;
      if (n <= MAX_QUIET_WAITS) {
        waits.set(s.pr, n);
        return { waiting: true };
      }
      waits.set(s.pr, 0);
      return { merged: false, askSuffix: "\n" + cardText };
    }

    waits.set(s.pr, 0);
    return { merged: false, askSuffix: "\n" + cardText };
  }

  const api = { tick, gateAndMerge, cliArgs, writeLocks, mergeAtHead, now: now || (() => Date.now()) };
  writeLocks();
  return api;
}
