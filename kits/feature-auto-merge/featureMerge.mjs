import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

const exec = promisify(execFile);
const query = `query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    defaultBranchRef { name }
    pullRequest(number: $number) {
      state isDraft mergeable baseRefName headRefOid
      commits(last: 1) {
        nodes {
          commit {
            oid
            statusCheckRollup {
              contexts(first: 100, after: $endCursor) {
                pageInfo { hasNextPage endCursor }
                nodes {
                  __typename
                  ... on CheckRun { isRequired(pullRequestNumber: $number) status conclusion }
                  ... on StatusContext { isRequired(pullRequestNumber: $number) state }
                }
              }
            }
          }
        }
      }
    }
  }
}`;

const normalize = (name) => String(name ?? "").trim().toLowerCase();
const businessKey = (name) => normalize(name).replace(/\s+/g, " ");

function readObject(path) {
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch { /* An unavailable file cannot enable automatic merges. */ }
}

function projectFor(repo, business, rules, projects) {
  const settings = new Map(Object.entries(projects).map(([name, entry]) => [normalize(name), entry?.step9]));
  const names = new Map([...Object.keys(projects), ...Object.keys(rules)].map((name) => [normalize(name), name]));
  const added = [...names.values()].filter((name) =>
    Object.keys(settings.get(normalize(name))?.added?.repos ?? {}).some((key) => normalize(key) === normalize(repo)));
  if (added.length) return added.length === 1 ? added[0] : undefined;

  const key = businessKey(business);
  if (!key) return;
  const matches = [...names.values()].filter((name) => {
    const saved = settings.get(normalize(name))?.business;
    if (saved) return businessKey(saved) === key;
    return normalize(name) === key || normalize(name) === key + "s";
  });
  return matches.length === 1 ? matches[0] : undefined;
}

async function readPullRequest(owner, repo, number) {
  // Required status and its commit OID come from the same GitHub response.
  const { stdout } = await exec("gh", ["api", "graphql", "--paginate", "--slurp", "-f", `query=${query}`,
    "-f", `owner=${owner}`, "-f", `repo=${repo}`, "-F", `number=${number}`], { timeout: 30_000, maxBuffer: 8 * 1024 * 1024 });
  return JSON.parse(stdout);
}

function passed(check) {
  if (check.__typename === "CheckRun") return check.status === "COMPLETED" && check.conclusion === "SUCCESS";
  return check.__typename === "StatusContext" && check.state === "SUCCESS";
}

function pending(check) {
  if (check.__typename === "CheckRun") {
    return ["QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING"].includes(check.status);
  }
  return check.__typename === "StatusContext" && ["EXPECTED", "PENDING"].includes(check.state);
}

export function featureMergeWaitCount(s) {
  const wait = s.featureMergeWait;
  return wait && wait.head === s.verifiedHead && wait.verifier === s.verifier ? wait.count : 0;
}

export function createFeatureMerge({ cfg, dir, merge, support = join(homedir(), "Library", "Application Support", "Cherry Flow") }) {
  // An opted-in PR that cannot merge skips the legacy feature shortcut and reaches the approval gate.
  return async function tryFeatureMerge(s, pr) {
    const base = pr.baseRefName;
    if (cfg.dryRun || !base || base === "main") return;
    const rules = readObject(join(support, "project-rules.json")) ?? {};
    if (!Object.values(rules).some((rule) => rule?.autoMergeFeature === true)) return;
    const projects = readObject(join(support, "projects.json"))?.projects ?? {};
    const repo = s.repo;
    const business = cfg.repos?.[repo]?.business;
    const project = projectFor(repo, business, rules, projects);
    if (!project || rules[project]?.autoMergeFeature !== true) return;

    const match = /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/([1-9]\d*)$/i.exec(s.pr);
    if (!match || normalize(`${match[1]}/${match[2]}`) !== normalize(repo)) return {};
    const head = pr.headRefOid;

    const locked = () => {
      const locks = readObject(join(dir, "auto-merge-locks.json"));
      return !locks || Object.keys(locks).some((name) => normalize(name) === normalize(repo));
    };

    try {
      const pages = await readPullRequest(match[1], match[2], match[3]);
      const defaultBranch = pages[0]?.data?.repository?.defaultBranchRef?.name;
      if (!defaultBranch || pages[0].errors?.length) return {};
      if (base === defaultBranch) return;
      if (!head || head !== s.verifiedHead || pr.state !== "OPEN" || pr.isDraft !== false || locked()) return {};

      const required = [];
      let unknownMergeability = false;
      for (const [index, page] of pages.entries()) {
        const repository = page.data?.repository;
        const live = repository?.pullRequest;
        if (page.errors?.length || repository?.defaultBranchRef?.name !== defaultBranch
          || live?.baseRefName !== base || live.headRefOid !== head || live.state !== "OPEN"
          || live.isDraft !== false || !["MERGEABLE", "UNKNOWN"].includes(live.mergeable)) return {};
        unknownMergeability ||= live.mergeable === "UNKNOWN";

        const commit = live.commits?.nodes?.[0]?.commit;
        const contexts = commit?.statusCheckRollup?.contexts;
        if (commit?.oid !== head || !Array.isArray(contexts?.nodes)
          || contexts.pageInfo?.hasNextPage !== (index < pages.length - 1)) return {};
        required.push(...contexts.nodes.filter((check) => check?.isRequired === true));
      }

      if (readObject(join(support, "project-rules.json"))?.[project]?.autoMergeFeature !== true) return;
      if (locked() || !required.length || required.some((check) => !passed(check) && !pending(check))) return {};
      if (unknownMergeability || required.some(pending)) return { waiting: true };
      await merge(s.pr, head, "--merge");
      return { text: `Verifier PASS and required CI green. Merged ${s.pr} into ${base} at ${head.slice(0, 7)}.` };
    } catch {
      return {};
    }
  };
}
