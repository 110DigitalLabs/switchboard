#!/usr/bin/env bash
# One health check. The launchd job runs it through run.sh, which copies
# scripts/health out of the clone first, so nothing the agent does to the
# clone can change this script mid-run:
#
#   cycle.sh [REPO]     REPO defaults to the checkout this script sits in
#
# Collects findings (collect.py). With none, it records the run and stops. With
# some, it starts Claude Code headless on prompt.md. The agent can only
# investigate, fix and commit on a local health/* branch; it cannot push,
# release or open PRs. This script then checks the fix against fixed rules and
# either releases it or pushes the branch as a PR, records the outcome and
# posts a notification.
#
# Environment (run.sh loads it from $SWITCHBOARD_HEALTH_HOME/env):
#   AUTO_RELEASE           "yes" to release fixes that pass the gate (default no)
#   MIN_HOURS_BETWEEN_RELEASES  default 24
#   AGENT_TIMEOUT_MINUTES  default 120
#   AGENT_BUDGET_USD       optional spend cap per run
#   plus what release.sh needs: DEVELOPER_ID_APPLICATION, TEAM_ID, NOTARY_PROFILE
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "${1:-$here/../..}" && pwd)
base=${SWITCHBOARD_HEALTH_HOME:-"$HOME/Library/Application Support/SwitchboardHealth"}
state="$base/state.json"
run_dir="$base/runs/$(date -u +%Y%m%dT%H%M%SZ)"

# The release gate. A fix ships on its own only if every changed path is
# outside these, it changes at most MAX_LINES lines, it adds a test that fails
# on origin/main and passes on the branch, and the whole suite passes.
FORBIDDEN='^(scripts/|Casks/|\.github/|\.claude/|project\.yml$|Switchboard\.xcodeproj/(project\.xcworkspace|xcshareddata)/|Sources/Switchboard/Updates/|Sources/Switchboard/Hooks/HookInstaller|Sources/Switchboard/MCP/OAuth|.*\.entitlements$|.*Info\.plist$)'
MAX_LINES=200
RELEASABLE='^(crash|stuck|hang|regression|metrickit):'

# The agent's code runs during tests and could plant git hooks. No hook runs
# for any git command from this script or the release scripts it starts.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

notify() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [$1] $2" >>"$base/notifications.log"
    osascript - "$1" "$2" >/dev/null 2>&1 <<'APPLESCRIPT' || true
on run argv
    display notification (item 2 of argv) with title "Switchboard health" subtitle (item 1 of argv)
end run
APPLESCRIPT
}

# Reads one string field of a JSON file; empty when missing.
field() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2]); print(v if isinstance(v,str) else "")' "$1" "$2"; }

xctest() { # xctest LOG [extra xcodebuild args...]
    local out=$1
    shift
    (cd "$repo" && xcodegen generate -q && xcodebuild -project Switchboard.xcodeproj -scheme Switchboard \
        -derivedDataPath build/DerivedData -skipPackagePluginValidation -skipMacroValidation test "$@") \
        >"$out" 2>&1
}

# A hash of the clone's git config and hooks; compared before and after the agent.
git_fingerprint() {
    { cat "$repo/.git/config"; find "$repo/.git/hooks" -type f -exec shasum {} + 2>/dev/null | sort; } | shasum | cut -d' ' -f1
}

release_allowed() {
    [[ "${AUTO_RELEASE:-no}" == yes ]] || { echo no; return; }
    python3 - "$state" "${MIN_HOURS_BETWEEN_RELEASES:-24}" <<'PY'
import datetime as dt, json, sys
try:
    last = json.load(open(sys.argv[1])).get("last_release")
except (OSError, ValueError):
    last = None
age = dt.datetime.now(dt.timezone.utc) - dt.datetime.fromisoformat(last) if last else None
print("yes" if age is None or age >= dt.timedelta(hours=float(sys.argv[2])) else "no")
PY
}

run_agent() {
    local work=$1
    local prompt budget=() allowed denied
    prompt=$(sed -e "s|\$RUN_DIR|$work|g" "$here/prompt.md")
    [[ -n "${AGENT_BUDGET_USD:-}" ]] && budget=(--max-budget-usd "$AGENT_BUDGET_USD")
    # Read anything; write only inside the clone and not its scripts or git
    # internals; run git only for local work, plus builds, tests and a few
    # read-only commands. Anything else is refused, not asked about.
    allowed=(
        Read Glob Grep "Write(./**)" "Edit(./**)"
        "Bash(git status:*)" "Bash(git diff:*)" "Bash(git log:*)" "Bash(git show:*)"
        "Bash(git blame:*)" "Bash(git grep:*)" "Bash(git rev-parse:*)" "Bash(git branch:*)"
        "Bash(git checkout:*)" "Bash(git switch:*)" "Bash(git add:*)" "Bash(git commit:*)"
        "Bash(git stash:*)" "Bash(git restore:*)"
        "Bash(xcodegen:*)" "Bash(xcodebuild:*)"
        "Bash(ls:*)" "Bash(cat:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(grep:*)" "Bash(wc:*)"
    )
    denied=(
        "Write(./scripts/**)" "Edit(./scripts/**)" "Write(./.git/**)" "Edit(./.git/**)"
        "Write(./.claude/**)" "Edit(./.claude/**)" "Write(./Casks/**)" "Edit(./Casks/**)"
        "Bash(git branch -D:*)" "Bash(git branch -d:*)" "Bash(git branch -m:*)" "Bash(git branch -M:*)"
    )

    # Job control gives the agent its own process group, so a timeout stops
    # it together with the builds and tests it started. It does not get the
    # signing settings.
    set -m
    (cd "$repo" && exec env -u DEVELOPER_ID_APPLICATION -u TEAM_ID -u NOTARY_PROFILE \
        claude -p "$prompt" --permission-mode dontAsk --allowedTools "${allowed[@]}" \
        --disallowedTools "${denied[@]}" ${budget[@]+"${budget[@]}"}) \
        >"$run_dir/claude.log" 2>&1 </dev/null &
    local agent=$!
    set +m
    (
        trap 'kill "$nap" 2>/dev/null; exit 0' TERM
        sleep $((${AGENT_TIMEOUT_MINUTES:-120} * 60)) &
        nap=$!
        wait "$nap"
        echo "timed out" >"$run_dir/timed-out"
        kill -TERM -- "-$agent" 2>/dev/null
    ) &
    local timer=$!
    set +e
    wait "$agent"
    agent_status=$?
    kill "$timer" 2>/dev/null
    wait "$timer" 2>/dev/null
    set -e
}

# Copies back only the files the agent is asked for: regular, small, not links.
take_agent_files() {
    local work=$1 name
    for name in outcome.json test.log; do
        local file="$repo/$work/$name"
        if [[ -f "$file" && ! -L "$file" ]] && (($(wc -c <"$file") < 5000000)); then
            cp "$file" "$run_dir/agent-$name"
        fi
    done
}

# Prints why BASE..COMMIT in REPO breaks the path or size rule; nothing when it does not.
check_diff() { # check_diff REPO BASE COMMIT
    local changed lines
    git -C "$1" merge-base --is-ancestor "$2" "$3" || { echo "the commit does not build on $2"; return; }
    changed=$(git -C "$1" diff --no-renames --name-only "$2" "$3")
    [[ -n "$changed" ]] || { echo "the branch changes nothing"; return; }
    if grep -Eq "$FORBIDDEN" <<<"$changed"; then
        echo "touches protected paths: $(grep -E "$FORBIDDEN" <<<"$changed" | tr '\n' ' ')"
        return
    fi
    grep -q '^Tests/' <<<"$changed" || { echo "adds no test"; return; }
    lines=$(git -C "$1" diff --no-renames --numstat "$2" "$3" -- . ':!Switchboard.xcodeproj' |
        awk '{ n += $1 + $2 } END { print n + 0 }')
    ((lines <= MAX_LINES)) || { echo "changes $lines lines; the limit is $MAX_LINES"; return; }
}

# Prints why the agent's branch may not ship on its own; prints nothing when it may.
gate() { # gate COMMIT TEST_ID SIGNATURES
    local commit=$1 test_id=$2 signatures=$3
    [[ "$(release_allowed)" == yes ]] || { echo "auto-release is off or ran in the last ${MIN_HOURS_BETWEEN_RELEASES:-24} h"; return; }
    grep -Eq "$RELEASABLE" <<<"$signatures" || { echo "only crashes, hangs and regressions ship on their own"; return; }
    [[ "$test_id" =~ ^SwitchboardTests/[A-Za-z0-9_]+/[A-Za-z0-9_]+\(\)$ ]] || { echo "no usable test_id (got '$test_id')"; return; }
    local problem
    problem=$(check_diff "$repo" "$base_commit" "$commit")
    [[ -z "$problem" ]] || { echo "$problem"; return; }

    # The whole suite passes on the branch.
    git -C "$repo" checkout -q -f "$commit"
    git -C "$repo" clean -q -ffdx
    if ! xctest "$run_dir/gate-suite.log"; then
        echo "the test suite fails on the branch (gate-suite.log)"
        return
    fi
    # The new test fails against origin/main's app code.
    git -C "$repo" checkout -q "$base_commit" -- Sources
    local result="$run_dir/gate-before.xcresult"
    rm -rf "$result"
    xctest "$run_dir/gate-before.log" -resultBundlePath "$result" "-only-testing:$test_id" || true
    git -C "$repo" checkout -q -f "$commit"
    # The result bundle, not the log, must show the test ran and failed; a
    # build that fails runs no test and does not count.
    if ! xcrun xcresulttool get test-results tests --path "$result" --compact 2>/dev/null |
        python3 -c '
import json, sys
target = sys.argv[1].split("/", 1)[1]
def cases(node):
    if node.get("nodeType") == "Test Case":
        yield node
    for child in node.get("children", []):
        yield from cases(child)
found = [n for root in json.load(sys.stdin).get("testNodes", []) for n in cases(root)
         if n.get("nodeIdentifier") == target]
sys.exit(0 if found and all(n.get("result") == "Failed" for n in found) else 1)
' "$test_id"; then
        echo "$test_id did not run and fail on origin/main (gate-before.log)"
        return
    fi
}

# Every step that pushes, signs or publishes runs in a fresh clone of origin,
# with the gated commit fetched in by hash, and without global or system git
# config: the gate ran the agent's tests again, and that code could have
# changed the working clone or ~/.gitconfig after the fingerprint check.
trusted() {
    env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        GIT_AUTHOR_NAME="$git_name" GIT_AUTHOR_EMAIL="$git_email" \
        GIT_COMMITTER_NAME="$git_name" GIT_COMMITTER_EMAIL="$git_email" "$@"
}

fresh_clone() { # fresh_clone DIR COMMIT
    rm -rf "$1"
    trusted git clone -q "$origin_url" "$1" &&
        trusted git -C "$1" fetch -q "$repo" "$2" &&
        [[ "$(trusted git -C "$1" rev-parse "$2^{commit}")" == "$2" ]]
}

ship() { # ship COMMIT NOTES_FILE: merge, bump the version, build, publish
    local commit=$1 notes=$2 dir="$run_dir/ship" version build
    fresh_clone "$dir" "$commit" || return 1
    # Checked again where the objects came from GitHub and the commit by hash.
    [[ "$(trusted git -C "$dir" rev-parse "origin/main^{commit}")" == "$base_commit" ]] || {
        echo "origin/main moved since the run began" >"$run_dir/release.log"; return 1; }
    local problem
    problem=$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 check_diff "$dir" "$base_commit" "$commit")
    [[ -z "$problem" ]] || { echo "fresh clone disagrees with the gate: $problem" >"$run_dir/release.log"; return 1; }
    tap_matches_remote || { echo "the Homebrew tap checkout differs from its remote" >"$run_dir/release.log"; return 1; }
    trusted git -C "$dir" merge -q --ff-only "$commit" || return 1
    version=$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9]+\.[0-9]+\.[0-9]+)"?.*/\1/p' "$dir/project.yml" | head -n 1)
    build=$(sed -nE 's/^[[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*"?([0-9]+)"?.*/\1/p' "$dir/project.yml" | head -n 1)
    [[ -n "$version" && -n "$build" ]] || return 1
    version="${version%.*}.$((${version##*.} + 1))"
    sed -i '' -E -e "s/^([[:space:]]*MARKETING_VERSION:[[:space:]]*)\"?[0-9.]+\"?/\1\"$version\"/" \
        -e "s/^([[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*)\"?[0-9]+\"?/\1\"$((build + 1))\"/" "$dir/project.yml"
    (cd "$dir" && xcodegen generate -q &&
        trusted git commit -q -m "Version $version" project.yml Switchboard.xcodeproj/project.pbxproj) || return 1
    (cd "$dir" && trusted scripts/release.sh) >"$run_dir/release.log" 2>&1 || return 1
    (cd "$dir" && trusted scripts/publish.sh "$notes") >"$run_dir/publish.log" 2>&1 || return 1
    echo "$version"
}

# publish.sh commits into the local Homebrew tap checkout; anything there that
# is not on its remote (a local commit, an edit) must not ride along.
tap_matches_remote() {
    local tap
    tap=$(brew --repo 110digitallabs/tap 2>/dev/null) && [[ -d "$tap/.git" ]] || return 1
    trusted git -C "$tap" fetch -q origin || return 1
    [[ -z "$(trusted git -C "$tap" status --porcelain --ignored)" ]] &&
        [[ "$(trusted git -C "$tap" rev-parse HEAD)" == "$(trusted git -C "$tap" rev-parse "@{upstream}")" ]]
}

open_pr() { # open_pr BRANCH COMMIT TITLE BODY_FILE: prints the PR URL
    local dir="$run_dir/pr"
    fresh_clone "$dir" "$2" 2>>"$run_dir/pr.log" || return 1
    trusted git -C "$dir" push -q origin "$2:refs/heads/$1" 2>>"$run_dir/pr.log" || return 1
    (cd "$dir" && trusted gh pr create --head "$1" --base main --title "$3" --body-file "$4") 2>>"$run_dir/pr.log" | tail -n 1
}

main() {
    mkdir -p "$run_dir"
    log "run $run_dir"
    set +e
    python3 "$here/collect.py" collect --out "$run_dir" --state "$state"
    local status=$?
    set -e
    if ((status == 0)); then
        python3 "$here/collect.py" record --out "$run_dir" --state "$state"
        log "healthy"
        return 0
    elif ((status != 3)); then
        notify "Check failed" "collect.py exited $status; see $run_dir"
        return 1
    fi

    # The agent works in build/health-run inside the clone (git ignores build/).
    local work=build/health-run
    rm -rf "${repo:?}/$work"
    mkdir -p "$repo/$work"
    cp "$run_dir/report.md" "$run_dir/findings.json" "$repo/$work/"
    # What this run found, held in memory before the agent starts: code the
    # agent writes runs as this user and could rewrite any file, findings.json
    # included.
    local actionable
    actionable=$(python3 -c 'import json,sys; print("\n".join(f["signature"] for f in json.load(open(sys.argv[1]))["findings"] if not f["needs_human"]))' "$run_dir/findings.json")
    # Taken before the agent runs; see trusted(). base is origin/main as
    # run.sh fetched it (base_commit): the local ref could be moved later.
    base_commit=$(git -C "$repo" rev-parse "origin/main^{commit}")
    origin_url=$(git -C "$repo" remote get-url origin)
    git_name=$(git -C "$repo" config user.name || echo "Switchboard health")
    git_email=$(git -C "$repo" config user.email || echo "health@localhost")
    agent_status=0
    local fingerprint
    fingerprint=$(git_fingerprint)
    run_agent "$work"
    take_agent_files "$work"
    if [[ "$(git_fingerprint)" != "$fingerprint" ]]; then
        # Something rewrote the clone's git config or hooks: trust nothing in
        # it. run.sh clones afresh next time.
        rm -rf "${repo:?}"
        notify "Needs you" "the clone's git config or hooks changed during the agent run; nothing shipped ($run_dir)"
        python3 "$here/collect.py" record --out "$run_dir" --state "$state"
        return 1
    fi
    # Only committed content goes any further: drop everything else the agent
    # left, ignored files and build products included, since xcodegen builds
    # every file under Sources/ whether git tracks it or not.
    git -C "$repo" reset -q --hard
    git -C "$repo" clean -q -ffdx

    local agent_outcome="$run_dir/agent-outcome.json" outcome="$run_dir/outcome.json"
    local action summary="" branch="" commit="" test_id="" title="" notes="" signatures=""
    if [[ -s "$agent_outcome" ]] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$agent_outcome" 2>/dev/null; then
        action=$(field "$agent_outcome" action)
        summary=$(field "$agent_outcome" summary)
        branch=$(field "$agent_outcome" branch)
        test_id=$(field "$agent_outcome" test_id)
        title=$(field "$agent_outcome" title)
        notes=$(field "$agent_outcome" release_notes)
        # Only signatures this run actually found, and not left for a person.
        signatures=$(python3 -c '
import json, sys
claimed = json.load(open(sys.argv[1])).get("signatures", [])
real = set(sys.argv[2].splitlines())
print("\n".join(s for s in claimed if isinstance(s, str) and s in real))
' "$agent_outcome" "$actionable")
    else
        action=failed
        summary="agent exited $agent_status without an outcome"
        [[ -f "$run_dir/timed-out" ]] && summary="agent timed out after ${AGENT_TIMEOUT_MINUTES:-120} minutes"
        signatures=$actionable
    fi
    case "$action" in ready | pr | investigated | failed) ;; *) summary="agent reported action '$action': $summary"; action=failed ;; esac

    # Only a health/* branch that builds on origin/main is taken any further.
    if [[ "$action" == ready || "$action" == pr ]]; then
        if [[ ! "$branch" =~ ^health/[A-Za-z0-9._-]+$ ]] ||
            ! git -C "$repo" rev-parse -q --verify "refs/heads/$branch" >/dev/null ||
            ! git -C "$repo" merge-base --is-ancestor "$base_commit" "$branch"; then
            summary="agent named no usable branch ('$branch'): $summary"
            action=failed
        else
            commit=$(git -C "$repo" rev-parse "refs/heads/$branch^{commit}")
        fi
    fi

    local final="$action" version="" pr_url="" reason=""
    if [[ "$action" == ready ]]; then
        reason=$(gate "$commit" "$test_id" "$signatures")
        if [[ -z "$reason" ]]; then
            local notes_file="$run_dir/notes.md"
            printf '%s\n' "${notes:-$summary}" >"$notes_file"
            if version=$(ship "$commit" "$notes_file"); then
                final=released
            else
                final=failed
                summary="release of $branch failed; see release.log and publish.log: $summary"
            fi
        else
            log "not releasing: $reason"
            final=pr
        fi
    fi
    if [[ "$final" == pr ]]; then
        local body="$run_dir/pr-body.md"
        {
            echo "$summary"
            echo
            if [[ -n "$reason" ]]; then echo "Not released on its own: $reason."; echo; fi
            echo "Finding(s): $(tr '\n' ' ' <<<"$signatures")"
            echo
            cat "$run_dir/report.md"
        } >"$body"
        if pr_url=$(open_pr "$branch" "$commit" "${title:-$summary}" "$body") && [[ -n "$pr_url" ]]; then
            summary="$summary $pr_url"
        else
            final=failed
            summary="could not open a PR for $branch (pr.log): $summary"
        fi
    fi

    python3 - "$outcome" "$final" "$summary" "$version" "$pr_url" "$branch" "$signatures" <<'PY'
import json, sys
out, action, summary, version, pr, branch, sigs = sys.argv[1:]
json.dump({"action": action, "summary": summary, "version": version, "pr_url": pr, "branch": branch,
           "signatures": [s for s in sigs.splitlines() if s]}, open(out, "w"), indent=2)
PY
    python3 "$here/collect.py" record --out "$run_dir" --state "$state" --outcome "$outcome"

    case "$final" in
        released) notify "Released $version" "$summary" ;;
        pr) notify "Fix waiting for review" "$summary" ;;
        investigated) notify "Looked, changed nothing" "$summary" ;;
        *) notify "Needs you" "$summary ($run_dir)" ;;
    esac
    log "$final: $summary"

    # Leave the clone where run.sh expects it, whatever happened.
    git -C "$repo" checkout -q -f main 2>/dev/null || true
}

# Wrapped in a function so bash has read the whole script before any of it runs.
main
