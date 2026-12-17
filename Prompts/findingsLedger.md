The independent verifier failed your PR {{pr_url}}. {{line}}

Open findings, each with an id:
{{findings}}

For each finding, either fix it on the same branch or dispute it. Before your RESULT line, write one line per finding:
F<n>: FIXED
F<n>: DISPUTE <one line: why it is not a defect in this card's Scope>

Then run the card's Verify commands again, push, and end with the RESULT line again (RESULT: PR <url>).
A disputed finding goes to the decider, who rules on it; do not change code for a finding you dispute.
Do not implement anything under "Follow-ups": those become separate cards. Stay inside the card's Scope and never unlock locked tests.
