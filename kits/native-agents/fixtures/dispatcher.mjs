import { makeEngine } from "./lib/engine.mjs";
import { t3Cli, ghCli, envCheck } from "./lib/adapters.mjs";

export function dispatcher({ cards, cfg, state, prompts, log, save, now }) {
  const engine = makeEngine({ trello: cards, t3: t3Cli({ t3ctl: cfg.t3ctl }), gh: ghCli(), env: envCheck(), cfg, state, prompts, log, save });
  return engine;
}
