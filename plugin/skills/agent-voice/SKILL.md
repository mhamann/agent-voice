---
name: agent-voice
description: Operate the agent-voice system that speaks alerts on the user's Mac when a coding agent needs attention. Use when the user asks to mute/unmute or test voice alerts, say something out loud on their Mac, change a machine's voice, loudness, ducking or meeting behaviour, connect a new machine, or figure out why an alert did or didn't play.
---

# Agent Voice

One Mac (the **receiver**) runs a daemon that speaks alerts with the Phonon 31M TTS model.
Agents on every machine send events to `http://127.0.0.1:47123`. On the Mac that is the daemon;
on other machines it is a reverse SSH tunnel the Mac keeps open to them.

- Claude Code sends events via hooks (this plugin, or hooks in `settings.json`):
  finished (Stop), permission prompts, questions (AskUserQuestion), plans (ExitPlanMode).
- Codex sends "finished" via its `notify` program in `config.toml`.
- The daemon summarizes long "finished" messages with a small Claude model, batches and
  dedupes them, picks a voice per machine, lowers other audio while speaking (ducking) and
  holds alerts while the user is in a meeting (any app using the microphone).

## Everyday commands (work on any connected machine)

The sender is on PATH as `agent-voice` (plugin `bin/`, or `~/.local/bin` from the installers).
If it isn't, use `"${CLAUDE_PLUGIN_ROOT}/bin/agent-voice"`.

```
agent-voice status          # daemon health, mute state, meeting apps, held alerts, last alert
agent-voice test            # speak a test alert from this machine (ignores mute and meetings)
agent-voice say TEXT...     # speak arbitrary text
agent-voice mute [MINUTES]  # mute (no number = until unmuted)
agent-voice unmute
```

`AGENT_VOICE=0` in an agent's environment silences that agent only. `AGENT_VOICE_DELEGATED=1` marks it as a sub-agent. If a command prints
"daemon unreachable", see Troubleshooting.

## Settings (receiver Mac only)

Edit `~/.config/agent-voice/config.json`, then restart the daemon:
`launchctl kickstart -k gui/$(id -u)/local.agent-voice.daemon`. Restarting drops alerts held
for a meeting, so check `agent-voice status` first.

| key | default | meaning |
|---|---|---|
| `voice` | `Freya` | default Phonon voice |
| `host_voices` | `{}` | machine name -> voice, e.g. `{"Mac": "Freya", "build-box": "Miles"}` |
| `host_names` | `{}` | raw machine name -> how it is spoken |
| `loudness_dbfs` | `-14` | speech level; higher is louder (about -11 max before it sounds squashed), `null` = raw |
| `volume` | `1.0` | extra gain on top (use to turn down) |
| `duck_level` | `0.15` | other audio level while speaking; `null` turns ducking off |
| `meeting_mode` | `hold` | `hold`: silent banner, spoken recap after the mic is free; `skip`: banner only; `off` |
| `meeting_clear_seconds` | `15` | how long the mic must be free before the recap |
| `meeting_ignore` | Apple speech services | substrings of bundle ids/paths of mic users that aren't meetings |
| `summarize`, `summary_model` | `true`, `claude-haiku-5-5` | a small model writes each alert line |
| `skip_status_updates` | `true` | stay silent when an agent's turn ends with a progress report (still running, waiting on CI/review, "next I'll...") rather than finished work or something to act on; logged as `skipped status update` |
| `skip_delegated_done` | `true` | drop "finished" alerts from sub-agents (T3 Code delegated tasks, or any agent run with `AGENT_VOICE_DELEGATED=1`); their parent reports back. Their permission prompts and questions still play. Logged as `ignored done from delegated task` |
| `speed` | `0` | Phonon `duration_delta`; negative is faster |
| `chime` | Glass.aiff | sound before an alert; `null` for none |

Voices come from the Phonon catalog: list them with
`~/.local/share/agent-voice/.venv/bin/python -c "import ptts; [print(v['name'], '-', v['description']) for v in ptts.catalog_voices() if v['language'] == 'en']"`.
A machine's spoken name is in `~/.config/agent-voice/host-name` on that machine.

## Setup tasks (need the repo: https://github.com/mhamann/agent-voice)

- **Install or upgrade the receiver** (on the Mac): `./install.sh`, or
  `./install.sh --codex-only` when this plugin provides the Claude hooks.
- **Connect another machine** (run on the Mac): `scripts/add-host.sh [--codex-only] SSH_HOST [SPOKEN_NAME]`.
  Needs key-based SSH from the Mac to that host. Prefer its Tailscale name over public or
  tunnelled hostnames. Then add `SPOKEN_NAME` to `host_voices` for a distinct voice.
  `scripts/add-host.sh --remove SSH_HOST` undoes it.
- **Codex / non-plugin Claude hooks on a machine**: `python3 scripts/install-hooks.py`
  (`--codex-only`, `--claude-only`, `--dry-run`, `--remove`). It patches `~/.claude`,
  `~/.t3/claude-*`, `~/.codex` and `~/.t3/codex-*`, with backups.
  Having both plugin and settings hooks is harmless: duplicates are dropped.

## Troubleshooting

Check `agent-voice status`, then `tail -50 ~/Library/Logs/agent-voice.log` on the Mac.

- **"daemon unreachable" on a remote machine**: the tunnel is down. On the Mac:
  `launchctl print gui/$(id -u)/local.agent-voice.tunnel.<SSH_HOST>` and
  `~/Library/Logs/agent-voice-tunnel-<SSH_HOST>.log`. Common causes: the SSH host key changed,
  the key isn't authorized, or the host is offline. The LaunchAgent retries every 20 s.
- **Nothing spoken, log says `in meeting (...)`**: an app holds the mic. Run
  `~/.local/share/agent-voice/duck/mic-users` to see which. If it isn't a call, close that
  tab or add it to `meeting_ignore`.
- **`skipped status update`**: the turn ended with a progress report, so nothing was spoken. Set `skip_status_updates` to `false` to hear these.
- **`duplicate`**: the same session sent the same kind of alert within 20 s.
- **`ducking failed ... falling back to afplay`**: the alert still played, just without
  lowering other audio. Usually the System Audio Recording permission for
  "Agent Voice Ducking" is off (System Settings > Privacy & Security), or the output device
  changed mid-alert.
- **`summary failed`**: the summary call failed and the first sentence was spoken instead.
  The model endpoint and token come from `env` in `~/.claude/settings.json`
  (`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_API_KEY`).
