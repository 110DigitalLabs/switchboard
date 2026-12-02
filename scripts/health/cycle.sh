#!/usr/bin/env bash
# One health check. The launchd job runs it through run.sh, from a clone kept
# at origin/main; it can also be run by hand from any clean checkout.
#
# Collects findings (collect.py). With none, it records the run and stops. With
# some, it starts Claude Code headless on prompt.md, which fixes, then either
# releases or opens a PR, and writes outcome.json; this script records the
# outcome and posts a notification.
#
# Environment (run.sh loads it from $SWITCHBOARD_HEALTH_HOME/env):
#   AUTO_RELEASE           "yes" to let the agent release on its own (default no)
#   MIN_HOURS_BETWEEN_RELEASES  default 24
#   AGENT_TIMEOUT_MINUTES  default 120
#   AGENT_BUDGET_USD       optional spend cap per run
#   plus what release.sh needs: DEVELOPER_ID_APPLICATION, TEAM_ID, NOTARY_PROFILE
set -euo pipefail

cd "$(dirname "$0")/../.."
repo=$(pwd)
base=${SWITCHBOARD_HEALTH_HOME:-"$HOME/Library/Application Support/SwitchboardHealth"}
state="$base/state.json"
run_dir="$base/runs/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$run_dir"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

notify() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [$1] $2" >>"$base/notifications.log"
    osascript - "$1" "$2" >/dev/null 2>&1 <<'APPLESCRIPT' || true
on run argv
    display notification (item 2 of argv) with title "Switchboard health" subtitle (item 1 of argv)
end run
APPLESCRIPT
}

log "run $run_dir"
set +e
python3 scripts/health/collect.py collect --out "$run_dir" --state "$state"
status=$?
set -e
if ((status == 0)); then
    python3 scripts/health/collect.py record --out "$run_dir" --state "$state"
    log "healthy"
    exit 0
elif ((status != 3)); then
    notify "Check failed" "collect.py exited $status; see $run_dir"
    exit 1
fi

release_allowed=no
if [[ "${AUTO_RELEASE:-no}" == yes ]]; then
    release_allowed=$(python3 - "$state" "${MIN_HOURS_BETWEEN_RELEASES:-24}" <<'PY'
import datetime as dt, json, sys
try:
    last = json.load(open(sys.argv[1])).get("last_release")
except (OSError, ValueError):
    last = None
if not last:
    print("yes")
else:
    age = dt.datetime.now(dt.timezone.utc) - dt.datetime.fromisoformat(last)
    print("yes" if age >= dt.timedelta(hours=float(sys.argv[2])) else "no")
PY
)
fi
log "findings; release allowed: $release_allowed"

# The agent works in build/health-run inside the clone (git ignores build/):
# its permissions let it write only inside the clone.
work=build/health-run
rm -rf "$work"
mkdir -p "$work"
cp "$run_dir/report.md" "$run_dir/findings.json" "$work/"

prompt=$(sed -e "s|\$RUN_DIR|$work|g" -e "s|\$RELEASE_ALLOWED|$release_allowed|g" scripts/health/prompt.md)
budget=()
[[ -n "${AGENT_BUDGET_USD:-}" ]] && budget=(--max-budget-usd "$AGENT_BUDGET_USD")

# No blanket permission bypass: the agent reads anything, writes only inside
# the clone, and runs only the commands its job needs. Anything else is
# refused rather than asked about, since nobody is there to answer.
allowed=(
    Read Glob Grep "Write(./**)" "Edit(./**)"
    "Bash(git:*)" "Bash(xcodegen:*)" "Bash(xcodebuild:*)"
    "Bash(gh pr create:*)" "Bash(gh pr view:*)" "Bash(gh pr list:*)"
    "Bash(scripts/release.sh:*)" "Bash(scripts/publish.sh:*)"
    "Bash(ls:*)" "Bash(cat:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(grep:*)" "Bash(wc:*)"
)
denied=(
    "Bash(git push --force:*)" "Bash(git push -f:*)" "Bash(git push --delete:*)"
    "Bash(git tag -d:*)" "Bash(git tag --delete:*)" "Bash(git branch -D:*)"
    "Bash(git clean:*)" "Bash(git config:*)"
)

set -m
claude -p "$prompt" --permission-mode dontAsk --allowedTools "${allowed[@]}" \
    --disallowedTools "${denied[@]}" ${budget[@]+"${budget[@]}"} \
    >"$run_dir/claude.log" 2>&1 </dev/null &
agent=$!
set +m
(
    trap 'kill "$nap" 2>/dev/null; exit 0' TERM
    sleep $((${AGENT_TIMEOUT_MINUTES:-120} * 60)) &
    nap=$!
    wait "$nap"
    echo "timed out" >"$run_dir/timed-out"
    kill -TERM -- "-$agent" 2>/dev/null
) &
timer=$!
set +e
wait "$agent"
agent_status=$?
kill "$timer" 2>/dev/null
wait "$timer" 2>/dev/null
set -e

cp -R "$work/." "$run_dir/" 2>/dev/null || true
outcome="$run_dir/outcome.json"
if [[ ! -s "$outcome" ]] || ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$outcome" 2>/dev/null; then
    reason="agent exited $agent_status without an outcome"
    [[ -f "$run_dir/timed-out" ]] && reason="agent timed out after ${AGENT_TIMEOUT_MINUTES:-120} minutes"
    python3 - "$run_dir/findings.json" "$outcome" "$reason" <<'PY'
import json, sys
findings = json.load(open(sys.argv[1]))["findings"]
json.dump({"action": "failed", "summary": sys.argv[3],
           "signatures": [f["signature"] for f in findings if not f["needs_human"]]}, open(sys.argv[2], "w"))
PY
fi
python3 scripts/health/collect.py record --out "$run_dir" --state "$state" --outcome "$outcome"

read -r action summary < <(python3 -c 'import json,sys; o=json.load(open(sys.argv[1])); print(o.get("action","?"), o.get("summary",""))' "$outcome")
case "$action" in
    released) notify "Released a fix" "$summary" ;;
    pr) notify "Fix waiting for review" "$summary" ;;
    investigated) notify "Looked, changed nothing" "$summary" ;;
    *) notify "Needs you" "$summary ($run_dir)" ;;
esac
log "$action: $summary"

# Leave the clone where run.sh expects it, whatever the agent did.
git -C "$repo" checkout -q main 2>/dev/null || true
