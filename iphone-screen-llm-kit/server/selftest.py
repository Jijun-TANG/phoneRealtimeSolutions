#!/usr/bin/env python3
"""Self-test: runs the relay in-process with a mock LLM and drives it with a
synthetic phone. No API key or iPhone needed.

  pip install -r requirements.txt websockets httpx
  python selftest.py
"""
import asyncio
import io
import json
import os
import socket
import sys
import threading
import time

os.environ.update({"MOCK_LLM": "1", "RELAY_TOKEN": "selftest", "SETTLE_S": "0.3",
                   "MIN_INTERVAL_S": "0.5", "MAX_WAIT_S": "2.0", "MOCK_DELAY_S": "0.2"})

import httpx  # noqa: E402
import uvicorn  # noqa: E402
import websockets  # noqa: E402
from PIL import Image, ImageDraw  # noqa: E402

import server  # noqa: E402  (reads the env above)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def screen(seed: int, blank: bool = False) -> bytes:
    img = Image.new("RGB", (1179, 2556), "white")
    if not blank:
        d = ImageDraw.Draw(img)
        y = 200 + (seed * 137) % 2000
        d.rectangle([80, y, 1100, y + 260], fill=(20, 40, 90))
        for i in range(10):
            d.rectangle([80, 80 + i * 220, 180 + ((seed + i) * 53) % 900, 130 + i * 220], fill=(70, 70, 70))
    buf = io.BytesIO()
    img.save(buf, "PNG")
    return buf.getvalue()


async def run(port: int) -> bool:
    ok = True

    def check(name, cond, info=""):
        nonlocal ok
        ok &= bool(cond)
        print(("  PASS  " if cond else "  FAIL  ") + name + (f"   [{info}]" if info else ""))

    url = f"ws://127.0.0.1:{port}/ws?token=selftest"
    async with websockets.connect(url, max_size=None) as ws:
        events = []

        async def reader():
            async for m in ws:
                events.append(json.loads(m))

        task = asyncio.create_task(reader())
        count = lambda kind: sum(e["type"] == kind for e in events)

        async def settle(seconds):
            await asyncio.sleep(seconds)

        for _ in range(4):                      # static screen
            await ws.send(screen(0))
            await asyncio.sleep(0.15)
        await settle(1.5)
        check("static screen -> 1 answer", count("answer") == 1, f"{count('answer')}")

        for s in range(1, 9):                   # scrolling: 8 different frames
            await ws.send(screen(s))
            await asyncio.sleep(0.12)
        await settle(1.8)
        check("scroll burst -> 1 more answer (newest frame only)", count("answer") == 2, f"{count('answer')}")

        deltas_before = count("delta")
        for _ in range(3):                      # blank screen -> SKIP
            await ws.send(screen(0, blank=True))
            await asyncio.sleep(0.1)
        await settle(1.2)
        check("nothing to say -> skip, no deltas leaked", count("skip") == 1 and count("delta") == deltas_before)

        await ws.send(json.dumps({"type": "ask", "text": "What is this?"}))
        await settle(0.8)
        check("explicit question answered", any(e.get("mode") == "ask" for e in events))
        task.cancel()

    async with httpx.AsyncClient(timeout=10) as c:
        r = await c.post(f"http://127.0.0.1:{port}/snapshot?token=selftest", content=screen(3))
        check("/snapshot (Shortcuts path)", r.status_code == 200, r.text[:50])
        r = await c.post(f"http://127.0.0.1:{port}/snapshot?token=wrong", content=screen(3))
        check("/snapshot rejects bad token", r.status_code == 401)
    return ok


def main() -> None:
    port = free_port()
    srv = uvicorn.Server(uvicorn.Config(server.app, host="127.0.0.1", port=port, log_level="warning"))
    threading.Thread(target=srv.run, daemon=True).start()
    for _ in range(100):
        if srv.started:
            break
        time.sleep(0.05)
    print(f"relay running on :{port} (mock LLM)")
    ok = asyncio.run(run(port))
    srv.should_exit = True
    print("\nall good" if ok else "\nsome checks failed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
