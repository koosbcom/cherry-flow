export function independentReviewers(choices, authors, reserve = []) {
  const seen = new Set(authors);
  return [...choices, ...reserve].filter(({ provider }) => {
    if (seen.has(provider)) return false;
    seen.add(provider);
    return true;
  });
}

export const listedThreadLimit = () => null;
export const recoveryEnabled = (fallback) => Boolean(fallback);
