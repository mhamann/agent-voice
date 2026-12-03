#!/usr/bin/env python3
"""Install agent-voice hooks into every Claude Code and Codex config dir on this machine.

Idempotent: removes earlier agent-voice entries before adding, backs up each file it changes.
  install-hooks.py            install
  install-hooks.py --remove   uninstall
  install-hooks.py --dry-run  show what would change
  --codex-only / --claude-only  limit to one agent (use --codex-only when the Claude Code
                                plugin provides the Claude hooks)
"""
import glob
import json
import os
import re
import shutil
import sys
import time

try:
    import tomllib
except ImportError:  # py<3.11
    tomllib = None

HOME = os.path.expanduser("~")
CMD = "$HOME/.local/bin/agent-voice hook"
BIN = os.path.join(HOME, ".local/bin/agent-voice")
TS = time.strftime("%Y%m%d-%H%M%S")
REMOVE = "--remove" in sys.argv
DRY = "--dry-run" in sys.argv
DO_CLAUDE = "--codex-only" not in sys.argv
DO_CODEX = "--claude-only" not in sys.argv


def hook(matcher=None):
    h = {"hooks": [{"type": "command", "command": CMD, "timeout": 5}]}
    if matcher:
        h["matcher"] = matcher
    return h


WANT = {
    "Stop": [hook()],
    "Notification": [hook()],
    "PermissionRequest": [hook()],
    "PreToolUse": [hook("AskUserQuestion|ExitPlanMode")],
}


def ours(entry):
    return any("agent-voice" in (h.get("command") or "") for h in entry.get("hooks", []))


def backup(path):
    if os.path.exists(path) and not DRY:
        shutil.copy2(path, "%s.bak-agent-voice-%s" % (path, TS))


def claude_dirs():
    dirs = [os.path.join(HOME, ".claude")] + glob.glob(os.path.join(HOME, ".t3/claude-*"))
    return [d for d in dirs if os.path.isdir(d)]


def codex_dirs():
    dirs = [os.path.join(HOME, ".codex")] + glob.glob(os.path.join(HOME, ".t3/codex-*"))
    return [d for d in dirs if os.path.isdir(d)]


def patch_claude(d):
    path = os.path.join(d, "settings.json")
    try:
        with open(path) as f:
            s = json.load(f)
    except FileNotFoundError:
        s = {}
    hooks = s.setdefault("hooks", {})
    for ev in set(hooks) | set(WANT):
        kept = [e for e in hooks.get(ev, []) if not ours(e)]
        if not REMOVE:
            kept += WANT.get(ev, [])
        if kept:
            hooks[ev] = kept
        else:
            hooks.pop(ev, None)
    if not hooks:
        s.pop("hooks")
    print("claude: %s %s" % ("would update" if DRY else "updated", path))
    if not DRY:
        backup(path)
        with open(path, "w") as f:
            json.dump(s, f, indent=2)
            f.write("\n")


NOTIFY_RE = re.compile(r"^notify\s*=.*$", re.M)


def patch_codex(d):
    path = os.path.join(d, "config.toml")
    try:
        with open(path) as f:
            text = f.read()
    except FileNotFoundError:
        text = ""
    current = None
    if tomllib and text:
        try:
            current = tomllib.loads(text).get("notify")
        except Exception as e:  # noqa: BLE001
            print("codex: skip %s (unparseable: %s)" % (path, e))
            return
    # unwrap a previous install: [BIN, "codex", "--then", *orig]
    orig = current
    if current and "agent-voice" in str(current[0]):
        orig = current[current.index("--then") + 1 :] if "--then" in current else None
    if REMOVE:
        new = orig
    else:
        new = [BIN, "codex"] + (["--then"] + list(orig) if orig else [])
    line = ("notify = " + json.dumps(new)) if new else None
    # notify must be a top-level key: replace the existing top-level line or insert at the top
    first_table = re.search(r"^\[", text, re.M)
    top = text[: first_table.start()] if first_table else text
    rest = text[len(top) :]
    if NOTIFY_RE.search(top):
        top = NOTIFY_RE.sub(lambda _: line or "", top, count=1)
    elif line:
        top = line + "\n" + top
    new_text = top + rest
    if tomllib:
        tomllib.loads(new_text)  # validate before writing
    print("codex:  %s %s -> notify=%s" % ("would update" if DRY else "updated", path, new))
    if not DRY and new_text != text:
        backup(path)
        with open(path, "w") as f:
            f.write(new_text)


def main():
    if not REMOVE and not os.path.exists(BIN):
        sys.exit("missing %s; install the agent-voice script first" % BIN)
    for d in claude_dirs() if DO_CLAUDE else []:
        patch_claude(d)
    for d in codex_dirs() if DO_CODEX else []:
        patch_codex(d)


if __name__ == "__main__":
    main()
