# agent-voice

Spoken alerts on your Mac when a coding agent on any of your machines needs you.

> **build-box, api-server. Claude has a question. Which database should the migration target?**

When Claude Code finishes, asks a question, wants permission or has a plan ready, or Codex
finishes a turn, a short alert is spoken on your Mac with
Phonon 31M (Gradium's small local TTS model, via the `ptts` package).

- **Every machine:** remote machines reach the Mac via reverse SSH tunnels the Mac keeps
  open. Nothing listens on the network.
- **Short:** each alert is one line, "<the work> needs you: <reason>", written by a small Claude
  model. Progress reports ("still running", "waiting on CI") are skipped; only finished
  work and things you must answer, decide or approve are spoken. Sub-agents
  (e.g. T3 Code delegated tasks) stay quiet unless they are blocked on you. Events are deduped and batched.
- **A voice per machine,** so you can tell where an alert came from without hearing a name.
- **Ducking:** other audio (music, videos) drops to 15% while the alert plays, then returns
  to its previous level. Works with any output device, e.g. AirPods and built-in speakers.
- **Meeting-aware:** while any app holds the microphone (Zoom, Teams, or Meet in a browser)
  alerts become silent banners, and a spoken recap plays after the call.

## Requirements

- Receiver: macOS 14.2+ on Apple Silicon, [uv](https://docs.astral.sh/uv/), Xcode command
  line tools.
- Other machines: `python3` and key-based SSH from the Mac (e.g. Tailscale SSH).
- Summaries: an Anthropic-compatible endpoint and token in `env` of `~/.claude/settings.json`
  (`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY`). Without it, the
  first sentence is spoken instead.

## Install

On the Mac:

```sh
git clone git@github.com:mhamann/agent-voice.git && cd agent-voice
./install.sh
agent-voice test
```

`install.sh` copies the daemon to `~/.local/share/agent-voice`, builds the Core Audio
helpers, starts LaunchAgent `local.agent-voice.daemon`, links `~/.local/bin/agent-voice`
and adds hooks to every Claude Code and Codex config dir (`~/.claude`, `~/.codex`,
`~/.t3/claude-*`, `~/.t3/codex-*`). Re-run it after pulling to upgrade.

The first alert while other audio is playing asks for **System Audio Recording** permission
for "Agent Voice Ducking". Allow it to get ducking; otherwise alerts play over your audio.

Connect another machine (run on the Mac):

```sh
scripts/add-host.sh my-server.tailnet.ts.net build-box    # SSH host, spoken name
```

### Claude Code plugin

The plugin carries the Claude Code hooks and an `agent-voice` skill, so an agent can mute,
test, retune or troubleshoot the system when you ask it to.

```sh
claude plugin marketplace add mhamann/agent-voice
claude plugin install agent-voice@agent-voice
```

Plugins are per config dir (`CLAUDE_CONFIG_DIR`). The machine still needs the sender's
tunnel, so set it up with the scripts above first; pass `--codex-only` to `install.sh` /
`add-host.sh` if you want the plugin to be the only source of Claude hooks. Having both is
harmless: the sender drops duplicate events.

## Use

```sh
agent-voice status          # health, mute, meeting state, held alerts
agent-voice test            # test alert from this machine
agent-voice say "hello"     # speak anything
agent-voice mute 60         # mute for an hour (no number = until unmute)
agent-voice unmute
```

`AGENT_VOICE=0` silences a single agent.

## Configure

`~/.config/agent-voice/config.json` on the Mac (see `config.example.json`), then
`launchctl kickstart -k gui/$(id -u)/local.agent-voice.daemon`. The full list of keys is in
[the skill](plugin/skills/agent-voice/SKILL.md#settings-receiver-mac-only).

## How it works

```
agent hook ──> agent-voice (sender) ──> 127.0.0.1:47123 ──(ssh -R tunnel)──> daemon on Mac
                                                                              │
             summarize (Claude) ─> Phonon TTS ─> AgentVoiceDuck.app ─> speakers
```

- `daemon/agent_voice_daemon.py` is the HTTP daemon: queue, dedupe, summaries, voices,
  loudness normalization, meeting hold.
- `duck/main.swift` (`AgentVoiceDuck.app`): plays the alert through a Core Audio process
  tap. It mutes other apps, plays their audio back at 15% under the voice, then hands audio
  back. It's packaged as an app so the TCC permission sticks to it.
- `duck/mic-users.swift` lists apps capturing the mic, for meeting detection.
- `plugin/bin/agent-voice` is the stdlib-only sender and CLI, the same file on every
  machine.
- `scripts/` holds `install-hooks.py` (Claude and Codex hook installer) and `add-host.sh`
  (connects a machine).

Logs: `~/Library/Logs/agent-voice.log` and `~/Library/Logs/agent-voice-tunnel-<host>.log`.
