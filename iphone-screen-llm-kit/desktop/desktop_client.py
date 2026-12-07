#!/usr/bin/env python3
"""
Desktop client for the Screen Copilot relay.

Streams a region of your screen (e.g. the window where your iPhone is mirrored),
prints the answers and speaks them. Use it to tune prompts, models and gating
before touching Xcode.

Mirror the iPhone on a Mac (both work in the EU, where Apple's iPhone Mirroring
app is not offered):
  * USB:   QuickTime Player > File > New Movie Recording > arrow next to the
           record button > Camera: your iPhone.
  * Wi-Fi: iPhone Control Center > Screen Mirroring > your Mac
           (Mac: System Settings > General > AirDrop & Handoff > AirPlay Receiver).

Usage
  pip install -r requirements.txt
  python desktop_client.py --url ws://localhost:8000/ws --token "$RELAY_TOKEN" \
      --region 100,80,430,930 --speak
  python desktop_client.py --url ... --replay ./screenshots     # no capture, replay files

--region is left,top,width,height in screen points (Cmd+Shift+4 shows them).
While it runs, type a question + Enter to ask about the current screen.
"""
from __future__ import annotations

import argparse
import asyncio
import io
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

import websockets
from PIL import Image

# ----------------------------------------------------------------- capture backends


class ScreencaptureBackend:
    """macOS built-in `screencapture` CLI. Grant Screen Recording permission to
    your terminal app the first time (System Settings > Privacy & Security)."""

    def __init__(self, region):
        self.region = region
        self.path = Path(tempfile.gettempdir()) / f"screen-copilot-{os.getpid()}.png"

    def grab(self) -> Image.Image:
        cmd = ["screencapture", "-x", "-t", "png"]
        if self.region:
            cmd.append("-R" + ",".join(str(v) for v in self.region))
        subprocess.run(cmd + [str(self.path)], check=True, timeout=15)
        with Image.open(self.path) as im:
            return im.convert("RGB")


class MssBackend:
    """Cross-platform capture with python-mss (Linux/Windows, or macOS fallback)."""

    def __init__(self, region, monitor):
        self.region, self.monitor, self.sct = region, monitor, None

    def grab(self) -> Image.Image:
        if self.sct is None:  # created on the capture thread; mss objects are per-thread
            import mss

            self.sct = (getattr(mss, "MSS", None) or mss.mss)()  # mss>=10 renamed the class
        r = self.region
        box = {"left": r[0], "top": r[1], "width": r[2], "height": r[3]} if r else self.sct.monitors[self.monitor]
        shot = self.sct.grab(box)
        return Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")


class ReplayBackend:
    """Cycles through saved screenshots, holding each for `hold` frames."""

    def __init__(self, folder, hold):
        exts = {".png", ".jpg", ".jpeg", ".webp", ".bmp"}
        self.files = sorted(p for p in Path(folder).iterdir() if p.suffix.lower() in exts)
        if not self.files:
            sys.exit(f"no images found in {folder}")
        self.hold, self.i = max(1, hold), 0

    def grab(self) -> Image.Image:
        path = self.files[(self.i // self.hold) % len(self.files)]
        self.i += 1
        with Image.open(path) as im:
            return im.convert("RGB")


def make_backend(args):
    if args.replay:
        return ReplayBackend(args.replay, args.hold)
    use_sc = args.backend == "screencapture" or (
        args.backend == "auto" and platform.system() == "Darwin" and shutil.which("screencapture")
    )
    return ScreencaptureBackend(args.region) if use_sc else MssBackend(args.region, args.monitor)


# --------------------------------------------------------------------------- speech


class Speaker:
    def __init__(self, enabled: bool):
        self.cmd = None
        if enabled:
            for exe in ("say", "espeak-ng", "espeak", "spd-say"):
                if shutil.which(exe):
                    self.cmd = exe
                    break
            if not self.cmd:
                print("(no TTS command found; answers will only be printed)")
        self.proc: subprocess.Popen | None = None

    def say(self, text: str) -> None:
        if not self.cmd:
            return
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()  # newest answer wins
        self.proc = subprocess.Popen([self.cmd, text], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# ----------------------------------------------------------------------------- main


def with_token(url: str, token: str | None) -> str:
    if not token:
        return url
    parts = urlsplit(url)
    query = dict(parse_qsl(parts.query))
    query.setdefault("token", token)
    return urlunsplit(parts._replace(query=urlencode(query)))


def encode(img: Image.Image, max_side: int) -> tuple[bytes, bytes]:
    img.thumbnail((max_side, max_side), Image.Resampling.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=80)
    fingerprint = img.convert("L").resize((32, 64), Image.Resampling.BOX).tobytes()
    return buf.getvalue(), fingerprint


async def run_session(args, backend, speaker, stats, pool) -> None:
    url = with_token(args.url, args.token)
    async with websockets.connect(url, max_size=None, ping_interval=20) as ws:
        print(f"connected to {args.url}")
        loop = asyncio.get_running_loop()

        async def sender():
            period = 1.0 / args.fps
            last_fp, last_sent = None, 0.0
            while True:
                t0 = time.monotonic()
                img = await loop.run_in_executor(pool, backend.grab)
                jpeg, fp = encode(img, args.max_side)
                # skip byte-identical screens (static screen), but keep a heartbeat frame
                if fp != last_fp or t0 - last_sent > 10:
                    await ws.send(jpeg)
                    last_fp, last_sent = fp, t0
                    stats["frames"] += 1
                await asyncio.sleep(max(0.0, period - (time.monotonic() - t0)))

        async def receiver():
            async for raw in ws:
                ev = json.loads(raw)
                kind = ev.get("type")
                if kind == "hello":
                    print(f"relay model: {ev.get('model')}")
                elif kind == "answer":
                    stats["answers"] += 1
                    print(f"\n>> {ev['text']}   ({ev.get('mode')}, {ev.get('latency_ms')} ms)")
                    speaker.say(ev["text"])
                elif kind == "skip":
                    print(".", end="", flush=True)
                elif kind == "error":
                    print(f"\n[relay error] {ev.get('message')}")

        async def asker():
            if not sys.stdin.isatty():
                return await asyncio.Event().wait()  # nothing to read; idle forever
            while True:
                line = await loop.run_in_executor(None, sys.stdin.readline)
                if not line:
                    return await asyncio.Event().wait()
                if line.strip():
                    await ws.send(json.dumps({"type": "ask", "text": line.strip()}))

        tasks = [asyncio.create_task(c()) for c in (sender, receiver, asker)]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in done:
                t.result()  # re-raise the failure
            raise ConnectionError("connection closed")
        finally:
            for t in tasks:
                t.cancel()


async def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default="ws://localhost:8000/ws")
    ap.add_argument("--token", default=os.getenv("RELAY_TOKEN"))
    ap.add_argument("--region", type=lambda s: [int(v) for v in s.split(",")], help="left,top,width,height")
    ap.add_argument("--monitor", type=int, default=1, help="mss monitor index when no --region")
    ap.add_argument("--backend", choices=["auto", "screencapture", "mss"], default="auto")
    ap.add_argument("--replay", help="folder of screenshots to replay instead of capturing")
    ap.add_argument("--hold", type=int, default=3, help="frames per replayed image")
    ap.add_argument("--fps", type=float, default=1.0)
    ap.add_argument("--max-side", type=int, default=1280)
    ap.add_argument("--speak", action="store_true", help="speak answers (say / espeak)")
    ap.add_argument("--once", action="store_true", help="smoke test: one frame + one question, then exit")
    ap.add_argument("--question", default="What is on this screen?", help="question used by --once")
    args = ap.parse_args()

    backend, speaker = make_backend(args), Speaker(args.speak)
    stats = {"frames": 0, "answers": 0}
    pool = ThreadPoolExecutor(max_workers=1)  # one capture thread
    delay = 1.0
    try:
        while True:
            try:
                if args.once:
                    await asyncio.wait_for(_once(args, backend, stats, pool), timeout=60)
                    return
                await run_session(args, backend, speaker, stats, pool)
            except (OSError, ConnectionError, websockets.WebSocketException) as exc:
                status = getattr(getattr(exc, "response", None), "status_code", None)
                if status in (401, 403):
                    sys.exit("relay rejected the connection: check --token / RELAY_TOKEN")
                print(f"\n[disconnected: {exc}] retrying in {delay:.0f}s")
                await asyncio.sleep(delay)
                delay = min(delay * 2, 30)
    finally:
        print(f"\nframes sent: {stats['frames']}, answers: {stats['answers']}")


async def _once(args, backend, stats, pool) -> None:
    """Smoke test: send one frame, ask about it, print the answer, exit."""
    async with websockets.connect(with_token(args.url, args.token), max_size=None) as ws:
        img = await asyncio.get_running_loop().run_in_executor(pool, backend.grab)
        await ws.send(encode(img, args.max_side)[0])
        stats["frames"] += 1
        await ws.send(json.dumps({"type": "ask", "text": args.question}))
        while True:
            ev = json.loads(await ws.recv())
            if ev.get("type") == "error":
                raise SystemExit(f"relay error: {ev.get('message')}")
            if ev.get("type") == "answer" and ev.get("mode") == "ask":
                stats["answers"] += 1
                print(f">> {ev['text']}   ({ev.get('latency_ms')} ms)")
                return


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
