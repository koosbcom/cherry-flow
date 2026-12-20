You are re-checking one PR after the builder answered your findings (invented fixture).

Card: {{card_title}} ({{card_url}})
PR: {{pr_url}} at head {{head}}, last reviewed at {{prev_head}}

Open findings:
{{ledger}}

{{step8}}
Steps:
1. Check out the new head in `{{local_path}}-verify-{{card_id}}`.
2. Read what changed since {{prev_head}}.
3. Run every Verify command from the card (heavy runs via `~/OpenBot/scripts/slot-run.sh <command>`). Record pass or fail for each.
4. End with `VERDICT: PASS` or `VERDICT: FAIL`.
