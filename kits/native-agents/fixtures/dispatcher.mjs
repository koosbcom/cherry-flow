import { makeEngine } from "./lib/engine.mjs";
import { t3Cli, ghCli, envCheck } from "./lib/adapters.mjs";

export function validate(repos) {
  for (const [r, rc] of Object.entries(repos)) {
    if (rc.builder.provider === rc.verifier.provider) throw new Error(`${r}: builder and verifier must use different providers`);
  }
}

export function dispatcher({ cards, cfg, state, prompts, log, save, now }) {
  const engine = makeEngine({ trello: cards, t3: t3Cli({ t3ctl: cfg.t3ctl }), gh: ghCli(), env: envCheck(), cfg, state, prompts, log, save, now });
  return engine;
}
