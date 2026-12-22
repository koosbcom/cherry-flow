export function verdictRetryPrompt(kind, card, currentHead) {
  if (!["none", "ambiguous"].includes(kind)
      || !currentHead || currentHead !== card.verifiedHead
      || !card.verifier || card.verdictRetried === card.verifier) return null;
  return [
    `Continue your independent review of the same commit (${currentHead}) in this thread. Finish any checks you started and use their results.`,
    "Report one verdict supported by the review. Put exactly one verdict line at the start of your final response, in the format from your original review instructions.",
    "Keep required findings and follow-ups after that line. Leave the pull request unchanged.",
  ].join("\n");
}
