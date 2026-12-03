"""agent-voice daemon: receives "agent needs attention" events and speaks them with Phonon 31m.

Listens on 127.0.0.1 only. Remote machines reach it through reverse SSH tunnels
(see the local.agent-voice.tunnel.* LaunchAgents), so nothing is exposed on the network.

Endpoints (JSON):
  POST /notify  {host, agent, project, kind, message, session?}   kind: done|permission|question|plan|info
  POST /say     {text}
  POST /mute    {minutes}          POST /unmute
  GET  /status
"""

from __future__ import annotations

import json
import logging
import os
import queue
import re
import subprocess
import tempfile
import threading
import time
import urllib.request
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import numpy as np
import ptts

HOME = Path.home()
CONFIG_PATH = HOME / ".config/agent-voice/config.json"
STATE_DIR = HOME / ".local/state/agent-voice"
MUTE_FILE = STATE_DIR / "muted_until"
DUCK_APP = Path(__file__).resolve().parent / "duck/AgentVoiceDuck.app"
MIC_USERS = Path(__file__).resolve().parent / "duck/mic-users"

DEFAULTS = {
    "port": 47123,
    "voice": "Freya",
    "speed": 0.0,  # Phonon duration_delta: negative = faster
    "chime": "/System/Library/Sounds/Glass.aiff",
    "volume": 1.0,  # speech volume (0..1+)
    "loudness_dbfs": -14.0,  # normalize speech RMS to this level (null = raw Phonon level, ~-22)
    "duck_level": 0.15,  # other audio level while speaking; null or 1 disables ducking
    "summarize": True,
    "summary_model": "claude-haiku-5-5",
    # Where to find an Anthropic-compatible endpoint + token for summaries.
    "llm_settings_file": str(HOME / ".claude/settings.json"),
    "dedupe_seconds": 20,
    "max_batch": 3,
    "host_names": {},  # map raw host -> spoken name
    "host_voices": {},  # map host (raw or spoken name) -> Phonon voice; others use "voice"
    # Meetings: any app holding the microphone (Zoom, Teams, Meet/Teams in Dia/Chrome, ...)
    # "hold": silent banner now, spoken recap once the mic is free; "skip": banner only; "off".
    "meeting_mode": "hold",
    "meeting_clear_seconds": 15,  # mic must be free this long before the recap plays
    "meeting_hold_minutes": 180,  # drop held alerts older than this
    # mic users that are NOT meetings (substring of bundle id or path, case-insensitive)
    "meeting_ignore": ["local.agent-voice", "com.apple.SpeechRecognitionCore", "com.apple.assistantd",
                       "com.apple.corespeech", "com.apple.siri"],
}

log = logging.getLogger("agent-voice")


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    try:
        cfg.update(json.loads(CONFIG_PATH.read_text()))
    except FileNotFoundError:
        pass
    except Exception as e:  # noqa: BLE001
        log.warning("bad config %s: %s", CONFIG_PATH, e)
    return cfg


# --------------------------------------------------------------------------- text helpers

MD_CODE = re.compile(r"```.*?```", re.S)
MD_INLINE = re.compile(r"`([^`]*)`")
MD_LINK = re.compile(r"\[([^\]]+)\]\([^)]+\)")
URL = re.compile(r"https?://\S+")
PATHISH = re.compile(r"(?:~|/)[\w.\-/]+(?::\d+)?")


def plain(text: str) -> str:
    text = MD_CODE.sub(" ", text)
    text = MD_LINK.sub(r"\1", text)
    text = MD_INLINE.sub(r"\1", text)
    text = URL.sub("a link", text)
    text = PATHISH.sub(lambda m: Path(m.group(0).split(":")[0]).name or "a file", text)
    text = re.sub(r"[*_#>|]+", " ", text)
    text = re.sub(r"^\s*[-•]\s+", "", text, flags=re.M)
    return re.sub(r"\s+", " ", text).strip()


def first_sentence(text: str, max_words: int = 24) -> str:
    text = plain(text)
    m = re.match(r"(.+?[.!?])(\s|$)", text)
    s = m.group(1) if m else text
    words = s.split()
    if len(words) > max_words:
        s = " ".join(words[:max_words]) + "…"
    return s


def normalize(pcm, target_dbfs, ceiling=0.89, knee=0.6):
    """Raise speech to a target RMS level (measured on voiced samples), then soft-limit peaks
    to `ceiling` (-1 dBFS) so it stays clean and leaves room for the ducked music under it."""
    if target_dbfs is None or pcm.size == 0:
        return pcm
    voiced = pcm[np.abs(pcm) > 0.01]
    if voiced.size == 0:
        return pcm
    rms = float(np.sqrt(np.mean(voiced ** 2)))
    gain = min(10 ** (float(target_dbfs) / 20) / rms, 8.0)
    x = pcm * gain
    a = np.abs(x)
    over = a > knee
    span = ceiling - knee
    a[over] = knee + span * np.tanh((a[over] - knee) / span)
    return np.sign(x) * a


def mic_users(ignore: list[str]) -> list[str]:
    """Apps currently capturing audio input, minus ignored ones (names like 'Dia', 'zoom.us')."""
    try:
        out = subprocess.run([str(MIC_USERS)], capture_output=True, text=True, timeout=4).stdout
    except Exception as e:  # noqa: BLE001
        log.warning("mic check failed: %s", e)
        return []
    apps = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        _, bundle, path = parts[:3]
        if any(i.lower() in (bundle + " " + path).lower() for i in ignore):
            continue
        m = re.search(r"/([^/]+)\.app/", path)
        apps.append(m.group(1) if m else (bundle or Path(path).name))
    return sorted(set(apps))


def notify_banner(title: str, text: str) -> None:
    """Silent macOS notification banner."""
    esc = lambda x: x.replace("\\", "\\\\").replace('"', '\\"')  # noqa: E731
    subprocess.run(["osascript", "-e", f'display notification "{esc(text)}" with title "{esc(title)}"'],
                   check=False, capture_output=True, timeout=5)


def speakable_name(name: str) -> str:
    name = re.sub(r"^\d{4}-\d{2}-\d{2}-", "", name or "")  # T3 scratch dirs are date-prefixed
    name = re.sub(r"-[0-9a-f]{6,}$", "", name)
    return re.sub(r"[-_.]+", " ", name).strip()


# --------------------------------------------------------------------------- summarizer


class Summarizer:
    PROMPT = (
        "You write pager-style voice alerts. Turn a coding agent's final chat message into ONE "
        "terse spoken sentence of AT MOST 15 words for a developer who is away from the screen. "
        "If the agent asks a question, needs a decision, or is blocked, say only that "
        "(e.g. 'Needs your call on running the production backfill now or tonight.'). "
        "Otherwise say the outcome (e.g. 'Invoice migration done, all tests pass.'). "
        "No markdown, paths, code, numbers lists, quotes or preamble. Output only the sentence."
    )

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.base = self.token = None
        try:
            env = json.loads(Path(cfg["llm_settings_file"]).expanduser().read_text()).get("env", {})
            self.base = env.get("ANTHROPIC_BASE_URL", "https://api.anthropic.com").rstrip("/")
            self.token = env.get("ANTHROPIC_AUTH_TOKEN") or env.get("ANTHROPIC_API_KEY")
        except Exception as e:  # noqa: BLE001
            log.info("no LLM settings for summaries (%s); using heuristic", e)

    def __call__(self, text: str) -> str:
        if not text.strip():
            return ""
        if len(plain(text).split()) <= 18:
            return first_sentence(text)
        if self.cfg.get("summarize") and self.token:
            try:
                return self._llm(text)
            except Exception as e:  # noqa: BLE001
                log.warning("summary failed, falling back: %s", e)
        return first_sentence(text)

    def _llm(self, text: str) -> str:
        body = {
            "model": self.cfg["summary_model"],
            "max_tokens": 80,
            "system": self.PROMPT,
            "messages": [{"role": "user", "content": text[-6000:]}],
        }
        req = urllib.request.Request(
            f"{self.base}/v1/messages",
            data=json.dumps(body).encode(),
            headers={
                "content-type": "application/json",
                "anthropic-version": "2023-06-01",
                "authorization": f"Bearer {self.token}",
                "x-api-key": self.token,
            },
        )
        with urllib.request.urlopen(req, timeout=8) as r:
            out = json.loads(r.read())
        s = "".join(b.get("text", "") for b in out.get("content", []) if b.get("type") == "text")
        s = plain(s).strip().strip('"')
        if not s:
            raise ValueError("empty summary")
        return s


# --------------------------------------------------------------------------- speaker


class Speaker:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        ptts.set_num_threads(4)
        t = time.time()
        self.tts = ptts.TTS(lang="en", quant="q8")
        voices = {cfg["voice"], *cfg.get("host_voices", {}).values()}
        for v in voices:  # warm up + download each configured voice once
            try:
                self.tts.synth("ready", voice=v)
            except Exception as e:  # noqa: BLE001
                log.warning("voice %r unavailable: %s", v, e)
        log.info("phonon loaded in %.1fs (voices %s)", time.time() - t, sorted(voices))
        self.lock = threading.Lock()

    def speak(self, text: str, chime: bool = True, voice: str | None = None) -> None:
        if not text:
            return
        with self.lock:
            kw = {"voice": voice or self.cfg["voice"]}
            if self.cfg.get("speed"):
                kw["conditions"] = {"duration_delta": float(self.cfg["speed"])}
            try:
                pcm = self.tts.synth(text, **kw)
            except Exception as e:  # noqa: BLE001  unknown voice -> fall back to default
                log.warning("voice %r failed (%s); using %s", kw["voice"], e, self.cfg["voice"])
                kw["voice"] = self.cfg["voice"]
                pcm = self.tts.synth(text, **kw)
            pcm = normalize(np.asarray(pcm, dtype=np.float32), self.cfg.get("loudness_dbfs"))
            pcm16 = (np.clip(pcm, -1, 1) * 32767).astype("<i2")
            with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
                path = f.name
            try:
                with wave.open(path, "wb") as w:
                    w.setnchannels(1)
                    w.setsampwidth(2)
                    w.setframerate(self.tts.sample_rate)
                    w.writeframes(pcm16.tobytes())
                use_chime = bool(chime and self.cfg.get("chime") and Path(self.cfg["chime"]).exists())
                if not self._play_ducked(path, use_chime):
                    if use_chime:
                        subprocess.run(["afplay", "-v", "0.5", self.cfg["chime"]], check=False)
                    subprocess.run(["afplay", "-v", str(self.cfg.get("volume", 1.0)), path], check=False)
            finally:
                os.unlink(path)

    def _play_ducked(self, wav: str, chime: bool) -> bool:
        """Play via the AgentVoiceDuck helper, which lowers all other audio while speaking.

        Launched with `open` so macOS attributes the System Audio Recording permission to the
        helper app itself. Returns False (caller falls back to afplay) if ducking is off or fails.
        """
        level = self.cfg.get("duck_level")
        if level is None or float(level) >= 1 or not DUCK_APP.exists():
            return False
        status = Path(tempfile.mkstemp(suffix=".status")[1])
        status.write_text("")
        args = ["--level", str(level), "--volume", str(self.cfg.get("volume", 1.0)), "--status", str(status)]
        if chime:
            args += ["--chime", self.cfg["chime"]]
        try:
            subprocess.run(["open", "-W", "-n", "-g", "-a", str(DUCK_APP), "--args", *args, wav],
                           check=False, timeout=120)
            result = status.read_text().strip()
        except Exception as e:  # noqa: BLE001
            result = f"error: {e}"
        finally:
            status.unlink(missing_ok=True)
        if result.startswith("played"):
            log.debug("ducked: %s", result)
            return True
        if result == "noaudio":  # nothing else playing, so nothing to duck
            return False
        log.warning("ducking failed (%s); falling back to afplay", result or "no status")
        return False


# --------------------------------------------------------------------------- event handling


class Hub:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.q: queue.Queue = queue.Queue()
        self.recent: dict[str, float] = {}
        self.summarize = Summarizer(cfg)
        self.speaker = Speaker(cfg)
        self.spoken = 0
        self.last: dict | None = None
        self.held: list[dict] = []  # composed alerts held during a meeting
        self.meeting: list[str] = []
        self.held_lock = threading.Lock()
        threading.Thread(target=self._worker, daemon=True).start()
        threading.Thread(target=self._meeting_watch, daemon=True).start()

    # mute state lives in a file so it survives restarts
    def muted_until(self) -> float:
        try:
            return float(MUTE_FILE.read_text().strip())
        except Exception:  # noqa: BLE001
            return 0.0

    def mute(self, minutes: float) -> float:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        until = time.time() + minutes * 60 if minutes > 0 else 4102444800  # "forever" = 2100
        MUTE_FILE.write_text(str(until))
        return until

    def unmute(self) -> None:
        MUTE_FILE.unlink(missing_ok=True)

    def submit(self, ev: dict) -> str:
        now = time.time()
        if self.muted_until() > now and not ev.get("force"):
            return "muted"
        kind = ev.get("kind", "info")
        # permission/question/plan for the same session collapse into one "attention" slot
        slot = "attention" if kind in ("permission", "question", "plan") else kind
        key = "|".join(
            str(ev.get(k, "")) for k in ("host", "session", "project")
        ) + f"|{slot}"
        if kind != "say":
            if now - self.recent.get(key, 0) < self.cfg["dedupe_seconds"]:
                return "duplicate"
            self.recent[key] = now
            self.recent = {k: t for k, t in self.recent.items() if now - t < 600}
        ev["_t"] = now
        self.q.put(ev)
        return "queued"

    def voice_for(self, ev: dict) -> str:
        hv = self.cfg.get("host_voices", {})
        host = str(ev.get("host") or "")
        spoken = self.cfg["host_names"].get(host, host)
        return hv.get(host) or hv.get(spoken) or self.cfg["voice"]

    def compose(self, ev: dict) -> str:
        if ev.get("kind") == "say":
            return plain(ev.get("text", ""))[:400]
        host = ev.get("host") or "unknown host"
        host = self.cfg["host_names"].get(host, host)
        project = speakable_name(ev.get("project", ""))
        agent = ev.get("agent") or "Agent"
        where = f"{host}, {project}." if project else f"{host}."
        msg = ev.get("message") or ""
        kind = ev.get("kind")
        if kind == "done":
            s = self.summarize(msg)
            return f"{where} {agent} finished. {s}" if s else f"{where} {agent} finished and is waiting for you."
        if kind == "permission":
            s = first_sentence(msg) or f"{agent} needs your permission."
            return f"{where} {s}"
        if kind == "question":
            s = first_sentence(msg, 30)
            return f"{where} {agent} has a question. {s}" if s else f"{where} {agent} has a question for you."
        if kind == "plan":
            return f"{where} {agent} has a plan ready for your review."
        return f"{where} {first_sentence(msg) or agent + ' needs your attention.'}"

    def _worker(self) -> None:
        while True:
            batch = [self.q.get()]
            time.sleep(0.4)  # let near-simultaneous events arrive so we can batch them
            while True:
                try:
                    batch.append(self.q.get_nowait())
                except queue.Empty:
                    break
            if self.muted_until() > time.time():
                batch = [e for e in batch if e.get("force")]
            mode = self.cfg.get("meeting_mode", "hold")
            if mode != "off" and batch and not all(e.get("force") for e in batch):
                apps = mic_users(self.cfg.get("meeting_ignore", []))
                if apps:
                    self.meeting = apps
                    keep = [e for e in batch if e.get("force")]
                    for ev in (e for e in batch if not e.get("force")):
                        self._hold(ev, apps, record=(mode == "hold"))
                    batch = keep
            limit = self.cfg["max_batch"]
            extra = max(0, len(batch) - limit)
            for i, ev in enumerate(batch[:limit]):
                try:
                    text = self.compose(ev)
                    voice = self.voice_for(ev)
                    log.info("speak [%s]: %s", voice, text)
                    self.speaker.speak(text, chime=(i == 0), voice=voice)
                    self.spoken += 1
                    self.last = {"text": text, "at": time.time()}
                except Exception:  # noqa: BLE001
                    log.exception("failed to speak %s", ev)
            if extra:
                hosts = sorted({str(e.get("host")) for e in batch[limit:]})
                self.speaker.speak(f"Plus {extra} more from {', '.join(hosts)}.", chime=False)

    def _hold(self, ev: dict, apps: list[str], record: bool) -> None:
        try:
            text = self.compose(ev)
        except Exception:  # noqa: BLE001
            log.exception("compose failed %s", ev)
            return
        log.info("in meeting (%s), %s: %s", ", ".join(apps), "holding" if record else "banner only", text)
        try:
            notify_banner("Agent needs you", text)
        except Exception as e:  # noqa: BLE001
            log.warning("banner failed: %s", e)
        if record:
            with self.held_lock:
                self.held.append({"text": text, "voice": self.voice_for(ev), "at": time.time()})

    def _meeting_watch(self) -> None:
        """While alerts are held, poll the mic; once it has been free long enough, speak a recap."""
        free_since = None
        while True:
            time.sleep(5)
            with self.held_lock:
                cutoff = time.time() - self.cfg.get("meeting_hold_minutes", 180) * 60
                self.held = [h for h in self.held if h["at"] > cutoff]
                pending = bool(self.held)
            if not pending:
                free_since = None
                self.meeting = []
                continue
            apps = mic_users(self.cfg.get("meeting_ignore", []))
            if apps:
                self.meeting, free_since = apps, None
                continue
            free_since = free_since or time.time()
            if time.time() - free_since < self.cfg.get("meeting_clear_seconds", 15):
                continue
            if self.muted_until() > time.time():
                continue  # keep holding until unmuted
            with self.held_lock:
                held, self.held = self.held, []
            self.meeting = []
            limit = self.cfg["max_batch"]
            n = len(held)
            log.info("meeting over, recapping %d alert(s)", n)
            intro = "While you were in your meeting, " + ("an agent needed you." if n == 1 else f"{n} alerts came in.")
            self.speaker.speak(intro, chime=True)
            for h in held[-limit:]:
                self.speaker.speak(h["text"], chime=False, voice=h["voice"])
            if n > limit:
                self.speaker.speak(f"Plus {n - limit} earlier.", chime=False)
            self.spoken += 1
            self.last = {"text": intro, "at": time.time()}


# --------------------------------------------------------------------------- HTTP


def make_handler(hub: Hub):
    class H(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):  # quiet
            log.debug(fmt, *args)

        def _json(self, code: int, obj: dict) -> None:
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def _body(self) -> dict:
            n = int(self.headers.get("content-length") or 0)
            if n > 256_000:
                raise ValueError("too large")
            return json.loads(self.rfile.read(n) or b"{}")

        def do_GET(self):
            if self.path in ("/status", "/health"):
                mu = hub.muted_until()
                return self._json(200, {
                    "ok": True,
                    "voice": hub.cfg["voice"],
                    "muted_until": mu if mu > time.time() else None,
                    "queued": hub.q.qsize(),
                    "spoken": hub.spoken,
                    "last": hub.last,
                    "meeting_apps": hub.meeting,
                    "held": [h["text"] for h in hub.held],
                })
            self._json(404, {"error": "not found"})

        def do_POST(self):
            try:
                body = self._body()
            except Exception as e:  # noqa: BLE001
                return self._json(400, {"error": str(e)})
            if self.path == "/notify":
                return self._json(200, {"result": hub.submit(body)})
            if self.path == "/say":
                return self._json(200, {"result": hub.submit({"kind": "say", "text": body.get("text", ""), "host": body.get("host", ""), "force": body.get("force", False)})})
            if self.path == "/mute":
                until = hub.mute(float(body.get("minutes", 0)))
                return self._json(200, {"muted_until": until})
            if self.path == "/unmute":
                hub.unmute()
                return self._json(200, {"muted_until": None})
            self._json(404, {"error": "not found"})

    return H


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    cfg = load_config()
    hub = Hub(cfg)
    srv = ThreadingHTTPServer(("127.0.0.1", int(cfg["port"])), make_handler(hub))
    log.info("listening on 127.0.0.1:%s", cfg["port"])
    srv.serve_forever()


if __name__ == "__main__":
    main()
