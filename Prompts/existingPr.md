This card already has an open PR: {{pr_url}}. Continue it instead of starting over:
- Get its branch with `gh pr view {{pr_url}} --json headRefName -q .headRefName`, then create your worktree on that branch: `git -C {{local_path}} fetch origin <branch> && git -C {{local_path}} worktree add {{local_path}}-dsp-{{card_id}} <branch>` (reuse the folder if it exists).
- Read the PR's failing checks and review comments first, fix them, push to the same branch, and end with RESULT: PR {{pr_url}}. Do not open a second PR.
