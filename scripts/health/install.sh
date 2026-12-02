#!/usr/bin/env bash
# Installs the scheduled health check as a launchd agent that runs at 02:00,
# 08:00, 14:00 and 20:00 (a slot missed while asleep runs on wake).
#
#   scripts/health/install.sh            install or update
#   scripts/health/install.sh --run-now  install, then start one run
#   scripts/health/install.sh --remove   unload and delete the agent (keeps state)
#
# Settings live in "$HOME/Library/Application Support/SwitchboardHealth/env",
# written on first install from the current environment; edit it afterwards.
set -euo pipefail

cd "$(dirname "$0")/../.."
label=dev.switchboard.health
base="$HOME/Library/Application Support/SwitchboardHealth"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"

if [[ "${1:-}" == --remove ]]; then
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    echo "Removed $label; state stays in $base"
    exit 0
fi

mkdir -p "$base/logs" "$HOME/Library/LaunchAgents"
cp scripts/health/run.sh "$base/run.sh"

if [[ ! -f "$base/env" ]]; then
    origin=$(git remote get-url origin)
    cat >"$base/env" <<EOF
# Read by run.sh before each health check.
SWITCHBOARD_ORIGIN=$origin
# Identity for the job's commits; empty uses your global git config.
SWITCHBOARD_GIT_NAME="$(git config user.name)"
SWITCHBOARD_GIT_EMAIL="$(git config user.email)"
# "yes" lets the agent release a narrow, tested fix on its own (see prompt.md).
AUTO_RELEASE=${AUTO_RELEASE:-yes}
MIN_HOURS_BETWEEN_RELEASES=24
AGENT_TIMEOUT_MINUTES=120
AGENT_BUDGET_USD=${AGENT_BUDGET_USD:-}
# For scripts/release.sh.
DEVELOPER_ID_APPLICATION="${DEVELOPER_ID_APPLICATION:-}"
TEAM_ID=${TEAM_ID:-}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
EOF
    echo "Wrote $base/env"
fi

hours=""
for hour in 2 8 14 20; do
    hours+="        <dict><key>Hour</key><integer>$hour</integer><key>Minute</key><integer>0</integer></dict>
"
done
cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$base/run.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <array>
$hours    </array>
    <key>StandardOutPath</key>
    <string>$base/logs/health.log</string>
    <key>StandardErrorPath</key>
    <string>$base/logs/health.log</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>LowPriorityIO</key>
    <true/>
</dict>
</plist>
EOF
plutil -lint -s "$plist"

launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$plist"
echo "Installed $label: runs at 02:00, 08:00, 14:00, 20:00. Log: $base/logs/health.log"

if [[ "${1:-}" == --run-now ]]; then
    launchctl kickstart "$domain/$label"
    echo "Started a run now."
fi
