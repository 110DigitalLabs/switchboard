#!/usr/bin/env bash
# What launchd runs. install.sh copies this file out of the repo, into
# $SWITCHBOARD_HEALTH_HOME, so updating the clone below never rewrites a
# script that is running. It resets the job's own clone to origin/main and
# runs that version of cycle.sh.
set -euo pipefail

base=${SWITCHBOARD_HEALTH_HOME:-"$HOME/Library/Application Support/SwitchboardHealth"}
export SWITCHBOARD_HEALTH_HOME=$base
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# shellcheck disable=SC1091
[[ -f "$base/env" ]] && set -a && source "$base/env" && set +a

lock="$base/lock"
if ! mkdir "$lock" 2>/dev/null; then
    # A lock older than six hours belongs to a run that died.
    if [[ -n "$(find "$lock" -maxdepth 0 -mmin +360 2>/dev/null)" ]]; then
        rm -rf "$lock" && mkdir "$lock"
    else
        echo "$(date '+%Y-%m-%d %H:%M:%S') another run holds $lock; skipping"
        exit 0
    fi
fi
trap 'rm -rf "$lock"' EXIT

repo="$base/repo"
if [[ ! -d "$repo/.git" ]]; then
    git clone -q "${SWITCHBOARD_ORIGIN:?set SWITCHBOARD_ORIGIN in $base/env}" "$repo"
fi
git -C "$repo" fetch -q --prune origin
git -C "$repo" checkout -q -f main
git -C "$repo" reset -q --hard origin/main
git -C "$repo" clean -q -fd -e build/ -e dist/
# Commits the job makes (fixes, version bumps) carry this identity.
[[ -n "${SWITCHBOARD_GIT_NAME:-}" ]] && git -C "$repo" config user.name "$SWITCHBOARD_GIT_NAME"
[[ -n "${SWITCHBOARD_GIT_EMAIL:-}" ]] && git -C "$repo" config user.email "$SWITCHBOARD_GIT_EMAIL"

# Runs older than 60 days are only clutter.
find "$base/runs" -mindepth 1 -maxdepth 1 -type d -mtime +60 -exec rm -rf {} + 2>/dev/null || true

# Run a copy taken before the agent can touch the clone.
rm -rf "$base/current"
cp -R "$repo/scripts/health" "$base/current"
bash "$base/current/cycle.sh" "$repo"
