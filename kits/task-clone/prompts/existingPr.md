Continue the open PR at {{pr_url}}. Run `gh pr checkout {{pr_url}}` from the task clone specified in the builder's Task workspace section ({{clone_path}}).
Treat any repositories listed here as read-only. Never change them: {{read_paths}}
Keep the task clone folder in place for dispatcher cleanup.
Read the PR's failing checks and review comments first. Fix them in the task clone. Push to the same head repository and branch, then end with RESULT: PR {{pr_url}}. Keep using this PR for the card.
