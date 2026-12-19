// Invented sample for the risk end-to-end tests.
export function isoDay(d: Date): string {
  return d.toISOString().slice(0, 10);
}
