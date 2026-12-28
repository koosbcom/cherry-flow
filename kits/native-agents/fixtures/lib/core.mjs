// Decider output: last "DECISION:" or "ESCALATE:" line; the text runs to the end of the message.
export function parseDecision(text = "") {
  const t = String(text);
  const all = [...t.matchAll(/^\s*\**(DECISION|ESCALATE):\**\s*/gim)];
  if (!all.length) return { kind: "none" };
  const m = all.at(-1);
  const body = t.slice(m.index + m[0].length).trim();
  if (!body) return { kind: "none" };
  return { kind: m[1].toUpperCase() === "DECISION" ? "decision" : "escalate", text: body };
}
