The independent verifier failed your PR {{pr_url}}. Fix each finding below on the same branch, run the card's Verify commands again, push, and end with the RESULT line again (RESULT: PR <url>).

Findings:
{{findings}}

Do not implement anything under "Follow-ups": those become separate cards. Stay inside the card's Scope and never unlock locked tests.

If a finding is wrong, do not change code for it: explain why in one line in your reply, and still end with the RESULT line.
