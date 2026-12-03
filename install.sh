#!/bin/bash
# Install the agent-voice receiver on this Mac (the machine that speaks).
#
#   ./install.sh                 daemon + helpers + sender + Claude/Codex hooks
#   ./install.sh --codex-only    same, but leave Claude hooks to the Claude Code plugin
#   ./install.sh --no-hooks      don't touch any agent config
#
# Installs to $AGENT_VOICE_HOME (default ~/.local/share/agent-voice), links the sender to
# ~/.local/bin/agent-voice and runs the daemon as LaunchAgent local.agent-voice.daemon.
# Re-run after pulling to upgrade. Needs uv, Xcode command line tools, macOS 14.2+.
set -euo pipefail
REPO="$(cd "$(dirname "$0")" && pwd)"
DEST="${AGENT_VOICE_HOME:-$HOME/.local/share/agent-voice}"
HOOKS=1; HOOK_ARGS=""; LAUNCHD=1
for a in "$@"; do
  case "$a" in
    --codex-only) HOOK_ARGS="--codex-only" ;;
    --no-hooks) HOOKS=0 ;;
    --no-launchd) LAUNCHD=0 ;;  # build/copy only (for testing)
    *) sed -n '2,10p' "$0"; exit 2 ;;
  esac
done
command -v uv >/dev/null || { echo "uv is required: https://docs.astral.sh/uv/"; exit 1; }

echo "== files -> $DEST"
mkdir -p "$DEST" "$HOME/.local/bin" "$HOME/.config/agent-voice" "$HOME/Library/Logs"
cp "$REPO/daemon/agent_voice_daemon.py" "$REPO/daemon/pyproject.toml" "$REPO/daemon/uv.lock" "$DEST/"
cp "$REPO/plugin/bin/agent-voice" "$REPO/scripts/install-hooks.py" "$DEST/"
chmod +x "$DEST/agent-voice"

echo "== python env (Phonon via ptts)"
(cd "$DEST" && uv sync --quiet)

echo "== Core Audio helpers"
"$REPO/duck/build.sh" "$DEST/duck"

[[ -f "$HOME/.config/agent-voice/config.json" ]] || cp "$REPO/config.example.json" "$HOME/.config/agent-voice/config.json"
[[ -f "$HOME/.config/agent-voice/host-name" ]] || echo "Mac" > "$HOME/.config/agent-voice/host-name"

[[ $LAUNCHD == 1 ]] || { echo "done (no LaunchAgent)"; exit 0; }
ln -sf "$DEST/agent-voice" "$HOME/.local/bin/agent-voice"

echo "== LaunchAgent"
LABEL=local.agent-voice.daemon
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$DEST/.venv/bin/python</string><string>$DEST/agent_voice_daemon.py</string>
  </array>
  <key>WorkingDirectory</key><string>$DEST</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/agent-voice.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/agent-voice.log</string>
</dict></plist>
EOF
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  launchctl kickstart -k "gui/$(id -u)/$LABEL"
else
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
fi

if [[ $HOOKS == 1 ]]; then
  echo "== agent hooks"
  python3 "$DEST/install-hooks.py" $HOOK_ARGS
fi

echo
echo "Installed. Try: agent-voice test"
echo "The first alert while other audio plays asks for System Audio Recording permission"
echo "(System Settings > Privacy & Security) for 'Agent Voice Ducking'; allow it so music ducks."
