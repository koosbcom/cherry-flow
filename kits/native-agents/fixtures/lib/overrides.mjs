const PROVIDERS = ["claudeAgent", "codex"];
const warn = () => {};

export function mergeOverrides(cfg, o) {
  const out = structuredClone(cfg);
  const g = { ...o.models };
    if (g.builder && g.verifier && g.builder.provider === g.verifier.provider) { warn(`models: builder and verifier would both be ${g.builder.provider}; their picks are ignored`); delete g.builder; delete g.verifier; }
  out.globalModels = g;
  for (const [repo, rc] of Object.entries(out.repos)) {
    const r = o.repos?.[repo];
    if (!r) continue;
    const cfgRepo = cfg.repos[repo];
    Object.assign(rc, r);
    if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider) {
      Object.assign(rc, cfgRepo);
    }
  }
  return out;
}

export function addedProblem(out, r) {
  if (r.builder.provider === r.verifier.provider) return `builder and verifier are both ${r.builder.provider}`;
  return null;
}

export function settingsFor(cfg, repo) {
  const biz = {}, glob = cfg.globalModels || {};
  const pickOf = (role, layers) => [layers.map((layer) => layer[role]).find(Boolean) || cfg.repos[repo][role]];
  const tries = [[biz, glob], [biz], [glob], []];
  let b, v, used = [];
  for (const layers of tries) { b = pickOf("builder", layers); v = pickOf("verifier", layers); used = layers; if (!(b[0] && v[0] && b[0].provider === v[0].provider)) break; }
  return { builder: b[0], verifier: v[0] };
}

export function cardRc(cfg, repo, picked) {
  const base = cfg.repos, rc = { ...base[repo], ...picked };
  if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider) { rc.builder = base[repo].builder; rc.verifier = base[repo].verifier; }
  return rc;
}
