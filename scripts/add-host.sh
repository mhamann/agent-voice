#!/bin/bash
# Connect a remote machine to the Mac's agent-voice daemon.
#   add-host.sh [--codex-only] SSH_HOST [SPOKEN_NAME]   install sender + hooks there, start a reverse tunnel
#   add-host.sh --remove SSH_HOST                        stop the tunnel and uninstall the hooks there
# --codex-only: skip the Claude settings.json hooks (that machine uses the Claude Code plugin).
# Needs non-interactive SSH from this Mac to SSH_HOST and python3 on the remote. Use the
# host's Tailscale name (or any SSH alias) so the tunnel follows it across networks.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
HOOK_ARGS=""
if [[ "${1:-}" == "--codex-only" ]]; then HOOK_ARGS="--codex-only"; shift; fi
PORT=47123
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

if [[ "${1:-}" == "--remove" ]]; then
  HOST="$2"; LABEL="local.agent-voice.tunnel.$HOST"
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
  ssh "${SSH_OPTS[@]}" "$HOST" 'python3 ~/.local/share/agent-voice/install-hooks.py --remove' || true
  echo "removed $HOST"; exit 0
fi

HOST="${1:?usage: add-host.sh SSH_HOST [SPOKEN_NAME]}"
NAME="${2:-$HOST}"
LABEL="local.agent-voice.tunnel.$HOST"

echo "== installing sender on $HOST"
ssh "${SSH_OPTS[@]}" "$HOST" 'mkdir -p ~/.local/share/agent-voice ~/.local/bin ~/.config/agent-voice'
scp -q "${SSH_OPTS[@]}" "$REPO/plugin/bin/agent-voice" "$REPO/scripts/install-hooks.py" "$HOST:.local/share/agent-voice/"
ssh "${SSH_OPTS[@]}" "$HOST" "chmod +x ~/.local/share/agent-voice/agent-voice \
  && ln -sf ~/.local/share/agent-voice/agent-voice ~/.local/bin/agent-voice \
  && printf '%s\n' '$NAME' > ~/.config/agent-voice/host-name \
  && python3 ~/.local/share/agent-voice/install-hooks.py $HOOK_ARGS"

echo "== starting reverse tunnel ($HOST:127.0.0.1:$PORT -> Mac:127.0.0.1:$PORT)"
cat > "$HOME/Library/LaunchAgents/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/ssh</string><string>-N</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=20</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>ConnectTimeout=15</string>
    <string>-o</string><string>ControlMaster=no</string>
    <string>-o</string><string>ControlPath=none</string>
    <string>-R</string><string>127.0.0.1:$PORT:127.0.0.1:$PORT</string>
    <string>$HOST</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>20</integer>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/agent-voice-tunnel-$HOST.log</string>
</dict></plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/$LABEL.plist"
sleep 4
ssh "${SSH_OPTS[@]}" "$HOST" '~/.local/bin/agent-voice status >/dev/null && echo "tunnel OK: $(hostname) reaches the Mac daemon"'
