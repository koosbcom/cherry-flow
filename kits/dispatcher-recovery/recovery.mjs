export function recoveryEnabled(fallback, repo) {
  return Boolean(fallback && (!fallback.recoveryRepos || fallback.recoveryRepos.includes(repo)));
}

// Keep the card's configured reviewer order, then consider the install's reserve.
export function independentReviewers(choices, authors, reserve = []) {
  const seen = new Set(authors);
  return [...choices, ...reserve].filter((pick) => {
    if (seen.has(pick.provider)) return false;
    seen.add(pick.provider);
    return true;
  });
}

export function listedThreadLimit(limits, thread, provider) {
  return limits.find((limit) => limit.id === thread && (!limit.provider || limit.provider === provider)) ?? null;
}

export function needsFreshBuilder(status, card, worktree, exists) {
  return status.state === "error"
    && /^(error|run failed)?$/i.test(status.lastError?.trim() || "")
    && !status.queued && !status.pendingRequests?.length
    && !card.stage && !card.promote && !card.builderRecovery
    && Boolean(worktree && exists(worktree));
}

export function freshBuilderArgs({ card, repo, worktree, selection, decisions, builder, review }) {
  const effort = selection.options?.find(({ id }) => id === "reasoningEffort" || id === "effort")?.value;
  return {
    project: repo.t3Project,
    title: `DSP ${card.shortLink} build recovery`,
    provider: selection.instanceId,
    model: selection.model,
    effort,
    prompt: [
      `Use the existing worktree ${JSON.stringify(worktree)}. Check its branch, status, and existing work before making changes. Preserve its files and commits. Do not create another worktree.`,
      builder,
      `Recorded decisions:\n${decisions}`,
      review,
    ].filter(Boolean).join("\n\n"),
  };
}
