Fixtures for `RiskEndToEndTests` (CF-332). Everything here is invented.

- `repo/`: the worktree each test copies into a temporary git repo; `src/app/main.ts` is the one importer of `src/util/date.ts`.
- `verdict.json`: what the fake judge answers inside the `--output-format json` envelope (small, two-way).
