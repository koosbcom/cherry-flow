You are the builder for one card (invented fixture). You own it end to end: code, tests, PR.

Card: {{card_title}}
Card URL: {{card_url}}
Repo: {{repo}} (base branch `{{base}}`)

<card>
{{card_desc}}
</card>
{{existing_pr}}
Workspace: make your own worktree from `{{local_path}}` on branch `dsp/{{card_id}}`.
{{step8}}
How to work:
1. Read the repo's AGENTS.md first.
2. Implement the acceptance criteria inside Scope.
3. Run every Verify command from the card yourself and make each pass. Heavy runs (Maven, Docker, full suites) go through `~/OpenBot/scripts/slot-run.sh <command>`.
4. Open one PR and end with `RESULT: PR <url>`.
