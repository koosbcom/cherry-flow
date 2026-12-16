#!/usr/bin/env node
// A stand-in for the cherry-risk CLI, used by the hook's tests and by the kit's apply check.
// It appends its argv as one JSON line to $FAKE_RISK_LOG, then prints the answer for its verb
// from the JSON object in $FAKE_RISK_ANSWERS ({"gate": {...}, "refresh": {...}, ...}).
// An answer {"exit": N, "stderr": "..."} makes it fail with that code instead.
import { appendFileSync, readFileSync } from "node:fs";

const argv = process.argv.slice(2);
if (process.env.FAKE_RISK_LOG) appendFileSync(process.env.FAKE_RISK_LOG, JSON.stringify(argv) + "\n");

const answers = process.env.FAKE_RISK_ANSWERS ? JSON.parse(readFileSync(process.env.FAKE_RISK_ANSWERS, "utf8")) : {};
const verb = argv[0];
const fallback = verb === "scan-reverts"
  ? { notices: [] }
  : { decision: "not-eligible", eligible: false, action: "none", head: "0000000000000000000000000000000000000000",
      reasons: ["no answer set"], cardText: "Not eligible: no answer set", checks: 0, comment: "unchanged" };
const answer = answers[verb] ?? fallback;

if (typeof answer.exit === "number" && answer.exit !== 0) {
  process.stderr.write((answer.stderr ?? "fake failure") + "\n");
  if (answer.stdout) process.stdout.write(answer.stdout + "\n");
  process.exit(answer.exit);
}
process.stdout.write(JSON.stringify(answer) + "\n");
