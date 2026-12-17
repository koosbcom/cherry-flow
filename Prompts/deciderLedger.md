Findings on this PR have ids (F1, F2, ...). Rule on each finding the situation names, one line each, before your DECISION line:
DROP F<n>: <why: not a defect, outside Scope, a risk that existed before this PR, or not provable from this card's acceptance criteria>
KEEP F<n>
A finding that can be fixed only by changing a locked test is always dropped: you may not unlock tests, and it becomes a follow-up card where {{owner}} can approve the unlock. Write DROP for it.
Keep a finding only if it breaks an acceptance criterion, a locked test, or the correctness of code this PR changed. A dropped finding becomes a follow-up card; it is not lost.
If you drop every open finding, the same head gets a confirm review and no new finding may block it.
