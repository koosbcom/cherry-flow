#!/usr/bin/env bash
# CF-633: S1 to S5 of the test link, for real, in the sandbox account written to environment.json by
# `cherry-flow env setup`. `swift test --filter TestLinkEndToEndTests` runs the same scenarios with no network.
#
#   CHERRY_E2E_SAMPLE_REPO=<owner/repo> scripts/test-link-e2e.sh
#
# CHERRY_E2E_SAMPLE_REPO is a GitHub repository you own, already made (private is fine): the sample app is pushed there
# to a branch cherry-e2e-<run>, because a deploy fetches its pinned commits from GitHub. The branch is deleted at the end.
# CHERRY_FLOW_CLI picks the cherry-flow binary (default: built from this checkout with `swift build`).
#
# S1  scripts/infra-diagram-probe.sh (the infra diagram on the plan and the deliverable, on screen)
# S2  link mode: ready, the link answers 200, /api/health answers 200 with the 8 components ok
# S3  e-mails mode with e2e-a@inbox.<domain> listed: a code asked for a and for e2e-b (not listed) gets the same status
#     and page, times within 300 ms; only a gets an e-mail in the inbox bucket; its code opens the app
# S4  a new commit makes the link stale; env redeploy, then env delete (what approving dev runs); 404 within 2 minutes
# S5  1 h expiry; every local process tied to the link is stopped; the account removes the stack within 75 minutes.
#     Time to ready and cost are logged; over 20 min or US$ 10 is only noted. Over US$ 5 the run cleans up and stops.
# At the end, and on any failure or Ctrl-C, every link of the run is deleted, and the run waits until no
# cherry-preview-<id> stack of its ids is left. Exits 0 only when S1 to S5 passed and none is left.
# Takes well over an hour (S5 waits for the real expiry): run it in the background, with its output in a file.
# The preview domain and the links' ids are never printed whole: the log goes into a pull request.
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1 AWS_PAGER=""

repo="$(cd "$(dirname "$0")/.." && pwd)"
support="$HOME/Library/Application Support/Cherry Flow"
envfile="$support/test-link/environment.json"

# Before anything else, and before AWS is touched: no environment.json, no run.
if [ ! -f "$envfile" ]; then
  echo "environment.json não encontrado: rode \`cherry-flow env setup\` (passos 1 e 2 do teste)" >&2
  exit 1
fi

say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
fail() { say "FAIL $*"; exit 1; }

# One value from environment.json, by a dotted path; empty when absent.
envvalue() {
  python3 -I -c 'import json,sys
v=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    v=v.get(k) if isinstance(v,dict) else None
print(v if isinstance(v,str) else "")' "$envfile" "$1"
}
profile="$(envvalue profile)"
region="$(envvalue region)"; region="${region:-us-east-1}"
domain="$(envvalue domain)"
inbox="$(envvalue stacks.edge.outputs.InboxBucket)"
[ -n "$profile" ] && [ -n "$domain" ] && [ -n "$inbox" ] || fail "environment.json lacks profile, domain or the InboxBucket output: run \`cherry-flow env setup\` again"
if [ -n "${AWS_PROFILE:-}" ] && [ "$AWS_PROFILE" != "$profile" ]; then
  say "note: AWS_PROFILE is $AWS_PROFILE, but environment.json names $profile; the run uses $profile"
fi
sample_repo="${CHERRY_E2E_SAMPLE_REPO:-}"
if ! printf '%s' "$sample_repo" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
  fail "set CHERRY_E2E_SAMPLE_REPO to a GitHub repository you own (owner/repo): the sample app is pushed there to be deployed"
fi

awsx() { aws --profile "$profile" --region "$region" --no-cli-pager "$@"; }
# The domain and the ids never reach the log whole.
mask() { sed -e "s/$(printf '%s' "$domain" | sed 's/[.[\*^$/]/\\&/g')/<domínio>/g" -e 's/\([a-z2-7]\{6\}\)[a-z2-7]\{20\}/\1…/g'; }
short() { printf '%s…' "${1:0:6}"; }
# One value of a JSON text by a dotted path; empty when the text is not JSON (a CLI's error sentence) or lacks it.
json() { python3 -I -c 'import json,sys
try: v=json.loads(sys.argv[1])
except ValueError: v=None
for k in sys.argv[2].split("."):
    v=v.get(k) if isinstance(v,dict) else None
print("" if v is None else (json.dumps(v) if isinstance(v,(dict,list)) else v))' "$1" "$2"; }

run="$(date -u +%Y%m%d%H%M%S)-$$"
work="$(mktemp -d "${TMPDIR:-/tmp}/cherry-e2e.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT # until the sweep's trap below takes over
branch="cherry-e2e-$run"
pushed=0
ids=()

cli="${CHERRY_FLOW_CLI:-}"
if [ -z "$cli" ]; then
  (cd "$repo" && swift build --product cherry-flow >"$work/build.log" 2>&1) || { tail -n 20 "$work/build.log"; fail "swift build --product cherry-flow"; }
  cli="$repo/.build/debug/cherry-flow"
fi
[ -x "$cli" ] || fail "no cherry-flow binary at $cli"
cf() { "$cli" env "$@"; }

stack_gone() { # 0 when describe-stacks no longer finds cherry-preview-<id>
  local out
  if out="$(awsx cloudformation describe-stacks --stack-name "cherry-preview-$1" 2>&1)"; then
    case "$(json "$out" Stacks)" in *DELETE_COMPLETE*) return 0 ;; esac
    return 1
  fi
  printf '%s' "$out" | grep -q 'does not exist'
}

cleanup() {
  local status=$? id left=0 deadline
  trap - EXIT INT TERM
  say "sweep: deleting the run's ${#ids[@]} link(s)"
  for id in "${ids[@]+"${ids[@]}"}"; do
    cf delete --id "$id" 2>&1 | mask | sed 's/^/  /'
  done
  deadline=$(( $(date +%s) + 30 * 60 ))
  for id in "${ids[@]+"${ids[@]}"}"; do
    until stack_gone "$id"; do
      [ "$(date +%s)" -ge "$deadline" ] && break
      sleep 20
    done
  done
  [ "${#ids[@]}" -gt 0 ] && {
  # Two looks per id: describe-stacks, and the list of every stack not DELETE_COMPLETE, in case one of them is wrong.
  # shellcheck disable=SC2016 # the backticks are a JMESPath literal, not a shell expansion
  names="$(awsx cloudformation list-stacks --query 'StackSummaries[?StackStatus!=`DELETE_COMPLETE`].StackName' --output text 2>/dev/null | tr '\t' '\n')"
  for id in "${ids[@]+"${ids[@]}"}"; do
    if ! stack_gone "$id" || printf '%s\n' "$names" | grep -qx "cherry-preview-$id"; then
      left=$((left + 1)); say "  left: cherry-preview-$(short "$id")"
    fi
  done
  }
  say "pilhas cherry-preview-* com ids do teste: $left"
  if [ "$pushed" -eq 1 ]; then
    git -C "$work/sample" push -q "https://github.com/$sample_repo.git" --delete "$branch" >/dev/null 2>&1 \
      || say "note: could not delete the branch $branch in the sample repository; delete it by hand"
  fi
  rm -rf "$work"
  [ "$left" -eq 0 ] || status=1
  if [ "$status" -eq 0 ]; then say "test-link e2e: OK"; else say "test-link e2e: FAILED"; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Deploys and puts the new id in $deployed_id and in the sweep's list. Not in a subshell, so the list keeps it.
deploy() {
  local out
  deployed_id=""
  out="$(cf deploy --pins "$pins" --project "Cherry Flow e2e" --deliverable "e2e-$run" "$@" 2>&1)" || { echo "$out" | mask; return 1; }
  deployed_id="$(json "$out" id)"
  [ -n "$deployed_id" ] || { echo "$out" | mask; return 1; }
  ids+=("$deployed_id")
}

# Waits until env status says ready (up to 45 minutes); prints the minutes from creation to ready.
wait_ready() {
  local id="$1" out state deadline=$(( $(date +%s) + 45 * 60 ))
  while :; do
    out="$(cf status --id "$id" 2>&1)"
    state="$(json "$out" state)"
    case "$state" in
      ready)
        python3 -I -c 'import sys,datetime as d
p=lambda s:d.datetime.strptime(s,"%Y-%m-%dT%H:%M:%SZ")
print(round((p(sys.argv[2])-p(sys.argv[1])).total_seconds()/60,1))' "$(json "$out" createdAt)" "$(json "$out" readyAt)"
        return 0 ;;
      failed | deleting | deleted | deleteFailed)
        echo "$out" | mask >&2; return 1 ;;
    esac
    [ "$(date +%s)" -ge "$deadline" ] && { say "not ready after 45 min: $(echo "$out" | mask)" >&2; return 1; }
    sleep 15
  done
}

# HTTP status of a GET; the body goes to $2 when given.
http() { curl -s -o "${2:-/dev/null}" -w '%{http_code}' --max-time 30 ${3:+-b "$3"} "$1"; }

# Waits until a GET of the URL answers 404, up to $2 seconds.
wait_404() {
  local url="$1" until=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$until" ]; do
    [ "$(http "$url")" = 404 ] && return 0
    sleep 10
  done
  return 1
}

# The run's total cost so far, in US$ (pending counts 0), and its words for the log.
cost_words() {
  local out
  out="$(cf status --id "$1" --cost 2>&1)"
  case "$(json "$out" cost.state)" in
    estimated) printf 'US$ %s (estimado)' "$(json "$out" cost.usd)" ;;
    final) printf 'US$ %s' "$(json "$out" cost.usd)" ;;
    *) printf 'pendente' ;;
  esac
}
check_budget() {
  local total=0 id out usd
  for id in "${ids[@]+"${ids[@]}"}"; do
    out="$(cf status --id "$id" --cost 2>/dev/null)"
    usd="$(json "$out" cost.usd)"
    [ -n "$usd" ] && total="$(python3 -I -c 'import sys;print(float(sys.argv[1])+float(sys.argv[2]))' "$total" "$usd")"
  done
  if python3 -I -c 'import sys;sys.exit(0 if float(sys.argv[1])>5 else 1)' "$total"; then
    fail "custo medido US$ $total passou de US$ 5: o teste para aqui, apaga o que fez e reporta"
  fi
}

say "run $run, profile $profile, region $region"

# --- env setup --check ------------------------------------------------------------------------------------------------
if ! cf setup --check > "$work/check.log" 2>&1; then
  mask < "$work/check.log"
  fail "env setup --check"
fi
say "env setup --check: ok"

# --- S1 ---------------------------------------------------------------------------------------------------------------
if "$repo/scripts/infra-diagram-probe.sh" > "$work/s1.log" 2>&1; then
  grep -E '^(PASS|FAIL) ' "$work/s1.log"
  say "PASS S1"
else
  cat "$work/s1.log"
  fail "S1: scripts/infra-diagram-probe.sh"
fi

# --- the sample app's repo --------------------------------------------------------------------------------------------
"$repo/scripts/make-test-link-sample.sh" "$work/sample" || fail "make-test-link-sample.sh"
git -C "$work/sample" push -q "https://github.com/$sample_repo.git" "HEAD:refs/heads/$branch" || fail "push the sample to $sample_repo ($branch)"
pushed=1
pins="$sample_repo@$(git -C "$work/sample" rev-parse HEAD)"
say "sample: $(git -C "$work/sample" rev-parse --short HEAD) on $sample_repo ($branch)"

# --- S2 ---------------------------------------------------------------------------------------------------------------
deploy --mode link || fail "S2: env deploy --mode link"
s2="$deployed_id"
url="https://$s2.$domain"
say "S2: deployed $(short "$s2")"
minutes="$(wait_ready "$s2")" || fail "S2: the link never got ready"
say "S2: tempo até ready: $minutes min"
code="$(http "$url/")"; [ "$code" = 200 ] || fail "S2: GET / answered $code"
code="$(http "$url/api/health" "$work/health.json")"
health="$(cat "$work/health.json" 2>/dev/null)"
say "S2: /api/health $code $(printf '%s' "$health" | mask)"
python3 -I -c 'import json,sys
h=json.load(open(sys.argv[1]))
names=("web","service","function","queue","database","cache","storage","external")
sys.exit(0 if all(h.get(n)=="ok" for n in names) else 1)' "$work/health.json" 2>/dev/null && [ "$code" = 200 ] \
  || fail "S2: /api/health is not 200 with the 8 components ok"
say "PASS S2"
cf delete --id "$s2" >/dev/null 2>&1 || true

# --- S3 ---------------------------------------------------------------------------------------------------------------
a="e2e-a@inbox.$domain"
b="e2e-b@inbox.$domain"
printf '%s\n' "$a" > "$work/emails.txt"
deploy --mode emails --emails-file "$work/emails.txt" || fail "S3: env deploy --mode emails"
s3="$deployed_id"
url="https://$s3.$domain"
say "S3: deployed $(short "$s3") with e2e-a@inbox.<domínio> on the list"
minutes="$(wait_ready "$s3")" || fail "S3: the link never got ready"
say "S3: tempo até ready: $minutes min"
code="$(http "$url/")"; [ "$code" = 302 ] || fail "S3: GET / without a cookie answered $code, not 302 to the sign-in page"

# One code request: prints "<status> <seconds>", the page in $2.
ask_code() {
  local body="email=$1" sum
  sum="$(printf '%s' "$body" | shasum -a 256 | cut -d' ' -f1)"
  curl -s -o "$2" -w '%{http_code} %{time_total}' --max-time 30 -X POST "$url/_cherry/login" \
    -H 'content-type: application/x-www-form-urlencoded' -H "x-amz-content-sha256: $sum" --data-binary "$body"
}
asked="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ta=(); tb=()
for round in 1 2 3; do
  read -r sa t <<< "$(ask_code "$a" "$work/a$round.html")"; ta+=("$t")
  read -r sb t <<< "$(ask_code "$b" "$work/b$round.html")"; tb+=("$t")
  [ "$sa" = 200 ] && [ "$sb" = 200 ] || fail "S3: code request answered $sa (listed) and $sb (not listed)"
  cmp -s "$work/a$round.html" "$work/b$round.html" || fail "S3: the page for a listed and an unlisted address differ"
done
diff_ms="$(python3 -I -c 'import sys,statistics as s
a=[float(x) for x in sys.argv[1].split()];b=[float(x) for x in sys.argv[2].split()]
print(round(abs(s.median(a)-s.median(b))*1000))' "${ta[*]}" "${tb[*]}")"
say "S3: status 200 and the same page for both; median times ${ta[*]} s vs ${tb[*]} s, difference $diff_ms ms"
[ "$diff_ms" -lt 300 ] || fail "S3: the times differ by $diff_ms ms (300 ms or more)"

# The mails SES stored in the inbox bucket since the requests: To and the code, one line each.
read_inbox() {
  local keys key
  keys="$(awsx s3api list-objects-v2 --bucket "$inbox" --prefix inbox/ --query "Contents[?LastModified>='$asked'].Key" --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$')"
  for key in $keys; do
    awsx s3api get-object --bucket "$inbox" --key "$key" "$work/mail.eml" >/dev/null 2>&1 || continue
    python3 -I -c 'import email,re,sys
from email import policy
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=policy.default)
body=m.get_body(preferencelist=("plain",)); text=body.get_content() if body else ""
c=re.search(r"code is (\d{6})",text)
print(str(m["To"] or "").strip().lower(), c.group(1) if c else "-")' "$work/mail.eml"
  done
}
deadline=$(( $(date +%s) + 5 * 60 ))
mails=""
until printf '%s\n' "$mails" | grep -q "^$a "; do
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 15; mails="$(read_inbox)"
done
sleep 60; mails="$(read_inbox)" # a late mail to b would show now
got_a="$(printf '%s\n' "$mails" | grep -c "^$a ")"; got_b="$(printf '%s\n' "$mails" | grep -c "^$b ")"
say "S3: inbox: $got_a e-mail(s) to e2e-a, $got_b to e2e-b"
[ "$got_a" -ge 1 ] && [ "$got_b" -eq 0 ] || fail "S3: only e2e-a must get a code"
code6="$(printf '%s\n' "$mails" | grep "^$a " | tail -n 1 | cut -d' ' -f2)"
[ "$code6" != "-" ] || fail "S3: the e-mail to e2e-a has no code"
cookie=""
for _ in $(seq 1 12); do
  body="email=$a&code=$code6"
  sum="$(printf '%s' "$body" | shasum -a 256 | cut -d' ' -f1)"
  out="$(curl -s -o /dev/null -D - --max-time 30 -X POST "$url/_cherry/login" -H 'content-type: application/x-www-form-urlencoded' \
    -H "x-amz-content-sha256: $sum" --data-binary "$body")"
  cookie="$(printf '%s' "$out" | tr -d '\r' | sed -n 's/^[Ss]et-[Cc]ookie: \(cf_preview=[^;]*\).*/\1/p' | head -n 1)"
  [ -n "$cookie" ] && break
  # The wait page spends nothing: the signing key is still reaching the edge.
  printf '%s' "$out" | head -n 1 | grep -q ' 200' || fail "S3: the code was refused ($(printf '%s' "$out" | head -n 1 | tr -d '\r'))"
  sleep 10
done
[ -n "$cookie" ] || fail "S3: the code never gave a cookie"
code="$(http "$url/" /dev/null "$cookie")"; [ "$code" = 200 ] || fail "S3: GET / with the cookie answered $code"
say "PASS S3"
cf delete --id "$s3" >/dev/null 2>&1 || true

# --- S4 ---------------------------------------------------------------------------------------------------------------
deploy --mode link || fail "S4: env deploy"
s4="$deployed_id"
say "S4: deployed $(short "$s4")"
minutes="$(wait_ready "$s4")" || fail "S4: the link never got ready"
say "S4: tempo até ready: $minutes min"
printf 'e2e %s\n' "$run" > "$work/sample/e2e-stamp.txt"
git -C "$work/sample" add e2e-stamp.txt
git -C "$work/sample" -c user.name="Cherry Flow e2e" -c user.email="e2e@example.invalid" commit -qm "e2e: new commit" || fail "S4: commit"
git -C "$work/sample" push -q "https://github.com/$sample_repo.git" "HEAD:refs/heads/$branch" || fail "S4: push the new commit"
newpins="$sample_repo@$(git -C "$work/sample" rev-parse HEAD)"
deployed="$(json "$(cf status --id "$s4")" pins)"
# TestLink.isStale: the pinned commits, in any order, are not the deployed ones.
stale="$(python3 -I -c 'import json,sys;print(str(sorted(json.loads(sys.argv[1]))!=sorted(sys.argv[2].split(","))).lower())' "$deployed" "$newpins")"
say "S4: isStale $stale"
[ "$stale" = true ] || fail "S4: a new commit did not make the link stale"
out="$(cf redeploy --id "$s4" --pins "$newpins" 2>&1)" || { echo "$out" | mask; fail "S4: env redeploy"; }
s4b="$(json "$out" id)"; ids+=("$s4b")
say "S4: redeployed as $(short "$s4b")"
minutes="$(wait_ready "$s4b")" || fail "S4: the redeployed link never got ready"
say "S4: tempo até ready: $minutes min"
state="$(json "$(cf delete --id "$s4b")" state)"
say "S4: env delete: $state"
[ "$state" = deleting ] || [ "$state" = deleted ] || fail "S4: env delete answered $state"
wait_404 "https://$s4b.$domain/" 120 || fail "S4: the link did not answer 404 within 2 minutes of the delete"
[ "$(http "https://$s4.$domain/")" = 404 ] || fail "S4: the link replaced by the redeploy still answers"
say "PASS S4"

# --- S5 ---------------------------------------------------------------------------------------------------------------
check_budget
deploy --mode link --expiry 1h || fail "S5: env deploy --expiry 1h"
s5="$deployed_id"
deployed_at=$(date +%s)
say "S5: deployed $(short "$s5") with a 1 h expiry"
minutes="$(wait_ready "$s5")" || fail "S5: the link never got ready"
say "S5: tempo até ready: $minutes min (alvo 20 min, só anotado)"
# Nothing on this Mac may keep the link: every Cherry Flow process whose command line names it is stopped.
pids="$(pgrep -f -- "$s5" | grep -vx "$$" || true)"
for pid in $pids; do kill "$pid" 2>/dev/null || true; done
say "S5: $(printf '%s' "$pids" | grep -c .) local process(es) tied to the link stopped"
deadline=$(( deployed_at + 75 * 60 ))
until stack_gone "$s5"; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "S5: cherry-preview-$(short "$s5") still exists 75 min after the deploy"
  sleep 60
done
say "S5: describe-stacks no longer finds cherry-preview-$(short "$s5"), $(( ($(date +%s) - deployed_at) / 60 )) min after the deploy"
cost="$(cost_words "$s5")"
say "S5: custo: $cost (alvo US$ 10, só anotado)"
check_budget
say "PASS S5"
