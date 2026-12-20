# OpenBot dispatcher

Moves example workflow cards with no LLM in the loop:
Ready → Building (builder thread) → Verifying (required CI, then an independent verifier thread) → Done or Needs Sergio.

- Scope: only cards whose description has `Repo: <repo>` listed in `config.json` `repos`.
- Stop rules: 2 verifier send-backs, 3 blocks, 3 CI-fix rounds, then Needs Sergio.
- Trello key/token live in the Keychain (service `openbot-dispatcher`, accounts `trello-key`, `trello-token`).
- Every decision is a line in `events.jsonl`. State is `state.json`.

Commands: `bash install.sh check | dry | live | stop`. Tests: `node --test test/*.test.mjs`.
