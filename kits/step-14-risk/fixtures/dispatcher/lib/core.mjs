// Invented stand-in for the dispatcher's lib/core.mjs, for the step-14 kit's tests. No real names.

export const repoOf = (title) => (String(title).match(/\[([^\]]+)\]/) || [])[1];
export const businessOf = (title) => String(title).split(":")[0].trim();
export const short = (sha) => String(sha || "").slice(0, 7);

// A toy risk score: small PRs are level A, the rest B.
export function scoreRisk(pr) {
  return { level: (pr.files ?? 0) <= 3 ? "A" : "B" };
}

// The owner rule: auto-merge is refused for ACME/locked and allowed everywhere else.
export function autoMergeAllowed(repo, _rc) {
  return repo !== "ACME/locked";
}
