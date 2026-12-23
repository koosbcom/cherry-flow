import { mkdirSync } from "node:fs";
import { readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";

const requestName = /^([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\.request\.json$/;
const resultName = /^[a-f0-9-]{36}\.result\.json(?:\.tmp)?$/;
const builderPhases = new Set(["building", "asking", "waiting", "ci", "verifying"]);
const selectionID = ({ instanceId, model }) => `${instanceId}/${model}`;
const modelID = /^(claudeAgent|codex|antigravity)\/([a-zA-Z0-9][a-zA-Z0-9._:/-]*)$/;
const stopped = status => ["idle", "error"].includes(status.state) && status.queued === 0 &&
  status.pendingRequests === 0 && status.settled !== true;

export function prepareModelChanges(directory) {
  const inbox = join(directory, "model-change-requests");
  mkdirSync(inbox, { mode: 0o700, recursive: true });
  return inbox;
}

async function flushAudit(card, state, { trello, save, log }) {
  const text = state.chatModelAudit;
  if (!text) return;
  try {
    const comments = await trello.comments(card.id);
    if (!comments.some(comment => comment.data?.text === text)) await trello.comment(card.id, text);
    delete state.chatModelAudit;
    save();
  } catch (error) {
    log({ card: card.shortLink, error: `builder model history: ${error.message}` });
  }
}

function recordChange(state, save) {
  const { id, before, model, approvedBy, changedAt } = state.chatModelPending;
  state.authors = [...new Set([...(state.authors ?? []), before.selection.split("/")[0], model.split("/")[0]])];
  delete state.limit;
  delete state.limitNoted;
  delete state.switchFails;
  delete state.chatModelPending;
  state.chatModelLastRequest = id;
  state.chatModelAudit = `Dispatcher | ${approvedBy} changed the builder model in Chat from ${before.selection} to ${model} at ${changedAt}. Request ${id}.`;
  save();
}

async function reconcileSwitch(card, state, { t3, save, log }) {
  const pending = state.chatModelPending;
  let actual;
  try { actual = await t3.modelSelection(pending.before.thread); }
  catch (error) {
    log({ card: card.shortLink, error: `confirm builder model: ${error.message}` });
    return "unconfirmed";
  }
  if (selectionID(actual) === pending.model) {
    recordChange(state, save);
    return "changed";
  }
  delete state.chatModelPending;
  save();
  return "failed";
}

export async function changeBuilderModel(request, card, state, deps) {
  const { t3, providers, rcOf, save, blocked, log } = deps;
  const target = typeof request.model === "string" ? modelID.exec(request.model) : null;
  if (!target || !request.before || typeof request.before.selection !== "string") return "failed";
  if (!card || !state?.builder || !builderPhases.has(state.phase) || blocked(card, state)) return "unavailable";
  if (state.chatModelLastRequest === request.id) return state.chatModelAudit ? "auditPending" : "changed";
  const thread = state.builder;
  if (thread !== request.before.thread) return "stale";
  if (state.chatModelPending || state.chatModelAudit || state.switching) return "busy";

  const [, provider, model] = target;
  try {
    const current = await t3.modelSelection(thread);
    if (selectionID(current) !== request.before.selection || request.model === request.before.selection) return "stale";
    if (!stopped(await t3.status(thread))) return "busy";

    const rc = rcOf(state);
    if ((!providers.on && rc.verifier?.provider === provider) || !(await providers.hasIndependentReviewer(state, rc, provider))) {
      return "noReviewer";
    }
    if (selectionID(await t3.modelSelection(thread)) !== request.before.selection) return "stale";
    if (!stopped(await t3.status(thread))) return "busy";
    if (request.expiresAt <= Date.now()) return "unconfirmed";
  } catch (error) {
    log({ card: card.shortLink, error: `change builder model: ${error.message}` });
    return "failed";
  }

  // The dispatcher can recover the author and history if it stops after T3 saves the new selection.
  const approvedBy = typeof request.approvedBy === "string"
    ? request.approvedBy.replace(/\s+/g, " ").trim().slice(0, 100)
    : "";
  state.chatModelPending = {
    id: request.id, before: request.before, model: request.model,
    approvedBy: approvedBy || "The user", changedAt: new Date().toISOString(),
  };
  save();
  try {
    await t3.switchTo(thread, { provider, model });
  } catch (error) {
    log({ card: card.shortLink, error: `switch builder model: ${error.message}` });
  }
  const result = await reconcileSwitch(card, state, deps);
  if (result !== "changed") return result;
  await flushAudit(card, state, deps);
  return state.chatModelAudit ? "auditPending" : "changed";
}

export async function runModelChanges({ inbox, socket, cards, tracked, ...deps }) {
  for (const [id, state] of Object.entries(tracked)) {
    const card = cards[id];
    if (!card) continue;
    if (state.chatModelPending) await reconcileSwitch(card, state, deps);
    if (state.chatModelAudit) await flushAudit(card, state, deps);
  }

  for (const entry of await readdir(inbox, { withFileTypes: true })) {
    if (!entry.isFile()) continue;
    const file = join(inbox, entry.name);
    try {
      if (resultName.test(entry.name) && Date.now() - (await stat(file)).mtimeMs > 5 * 60_000) await rm(file, { force: true });
      const match = requestName.exec(entry.name);
      if (!match) continue;
      const request = JSON.parse(await readFile(file, "utf8"));
      let result = "failed";
      if (request?.socket === socket && typeof request.card === "string" && /^CF-[0-9]+$/.test(request.card) && Number.isSafeInteger(request.expiresAt)) {
        if (request.expiresAt > Date.now()) {
          result = await changeBuilderModel({ ...request, id: match[1] }, cards[request.card], tracked[request.card], deps);
        } else {
          result = "unconfirmed";
        }
      }
      const response = join(inbox, match[1] + ".result.json");
      await writeFile(response + ".tmp", JSON.stringify(result), { mode: 0o600 });
      await rename(response + ".tmp", response);
      await rm(file, { force: true });
    } catch (error) {
      if (error.code !== "ENOENT") deps.log({ error: `builder model request: ${error.message}` });
    }
  }
}
