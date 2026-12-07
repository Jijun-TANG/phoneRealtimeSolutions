# iPhone Screen Copilot: starter kit

Stream your iPhone screen to a vision LLM (Claude, GPT, Gemini… through OpenRouter
or any OpenAI-compatible API) and get spoken answers in near real time.

```
iPhone ──JPEG frames, only when the screen changes──▶ relay ──gated frames──▶ LLM
   ▲                                                  │
   └──────────── answer / SKIP (JSON) ────────────────┘   spoken on the phone
```

```
server/   relay: change detection, gating, LLM streaming (FastAPI)   server.py  selftest.py
desktop/  Mac/PC client: streams a mirrored iPhone window             desktop_client.py
ios/      iOS 27 app: ScreenCaptureKit capture, spoken answers        ScreenStreamer.swift  ScreenCopilotApp.swift
```

---

## 1. Run the relay

```bash
cd server
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
pip install websockets httpx && python selftest.py   # optional: mock LLM, no key needed

export LLM_API_KEY=sk-or-...                 # OpenRouter key
export RELAY_TOKEN=$(openssl rand -hex 16)   # shared secret for your phone
uvicorn server:app --host 0.0.0.0 --port 8000
```

The default model is `anthropic/claude-haiku-5.5` through OpenRouter. `.env.example`
shows other providers (OpenAI direct, Ollama for fully local, …).
Set `MOCK_LLM=1` to try the pipeline without a key. Set `REPLY_LANGUAGE=French` to get answers in French.

Expose it to the phone over TLS (iOS won't open plain `ws://` to the internet):

```bash
cloudflared tunnel --url http://localhost:8000   # prints https://<random>.trycloudflare.com
```

Your relay URL is then `wss://<random>.trycloudflare.com/ws`. Tailscale or ngrok work too.

---

## 2. Three ways to feed it

### A. No iOS code: mirror the iPhone to a Mac (fastest way to prototype)

Apple's *iPhone Mirroring* app isn't offered in the EU, but these work everywhere:

* **USB:** QuickTime Player → File → New Movie Recording → arrow next to the record
  button → Camera: your iPhone.
* **Wi-Fi:** iPhone Control Center → Screen Mirroring → your Mac
  (Mac: System Settings → General → AirDrop & Handoff → AirPlay Receiver).

```bash
cd desktop && pip install -r requirements.txt
python desktop_client.py --url ws://localhost:8000/ws --token "$RELAY_TOKEN" \
    --region 100,80,430,930 --speak
```

`--region` is left,top,width,height of the mirrored window in screen points
(Cmd+Shift+4 shows the coordinates). While it runs, type a question and press Enter
to ask about the current screen. `--once` is a one-shot smoke test, and `--replay DIR`
replays saved screenshots. On macOS it uses the built-in `screencapture` tool, so give
your terminal Screen Recording permission.

### B. No app: an iOS Shortcut on Back Tap (on demand, any iOS version)

1. Shortcuts → New Shortcut, with these actions:
   * **Take Screenshot**
   * **Get Contents of URL**: URL `https://<tunnel>/snapshot?token=<RELAY_TOKEN>`,
     Method **POST**, Request Body **File** → *Screenshot*
   * **Speak Text** → *Contents of URL*
2. Settings → Accessibility → Touch → Back Tap → Double Tap → your shortcut
   (or put it on the Action Button).
3. To ask a question, add **Dictate Text** first and append `&q=` plus the dictated
   text (through **URL Encode**) to the URL.

Double-tap the back of the phone in any app and you hear the answer a few seconds later.

### C. Live streaming app (iOS 27+)

iOS 27 brought ScreenCaptureKit to iPhone. Capture now runs inside the app process:
no Broadcast Upload Extension and no 50 MB extension memory cap. With the `screen-capture`
background mode it keeps running while you use other apps.

1. Xcode 27 → New Project → iOS App (SwiftUI), deployment target **iOS 27**.
   Replace the generated `ContentView.swift` and `…App.swift` with the two files in `ios/`.
2. Info.plist → `UIBackgroundModes`: add **`screen-capture`** and **`audio`**.
   Signing & Capabilities → Background Modes covers Audio. Add `screen-capture` by hand
   in the Info tab if there's no checkbox for it.
3. Run on a real iPhone. Enter `wss://…/ws` and the token, tap **Start screen copilot**,
   choose **Entire Screen**, then use any app. Answers are spoken through AirPods or the speaker.

What the app does on the wire:
* sends at most 2 fps, with a trailing edge so the settled screen is always sent;
* skips frames that look unchanged, so a static screen uses no data;
* keeps only one frame in flight, and the newest frame always wins;
* has ScreenCaptureKit scale frames to 1280 px;
* reconnects automatically and sends keep-alive pings.

Notes:
* **This Swift code has not been compiled.** It was written against Apple's iOS 27 docs
  and the "Capturing screen content on iOS" sample, without access to Xcode. If Xcode flags
  an API mismatch, the fix-it is usually trivial. If you hit actor-isolation errors, set
  *Default Actor Isolation* to `nonisolated` in Build Settings.
* A developer report on Apple's forums says App Store Connect currently rejects the
  `screen-capture` background-mode value. That doesn't affect apps you install from Xcode.
* iOS has no overlays over other apps. Notification banners have been reported to be
  suppressed while the screen is being captured. That's why answers are spoken.
* **iOS 26 or earlier:** you need a ReplayKit Broadcast Upload Extension instead
  (separate process, hard 50 MB memory cap). It's deprecated in iOS 27 but still works.
  The least painful route is LiveKit's Swift SDK (`LKSampleHandler` + `setScreenShare(enabled: true)`)
  feeding a LiveKit agent. Otherwise, use path B.

---

## 3. Pick a model

| Goal | Settings |
|---|---|
| Cheap and fast (default) | `LLM_MODEL=anthropic/claude-haiku-5.5` |
| Harder screens (dense text, multi-step reasoning) | `LLM_MODEL=anthropic/claude-sonnet-5.5` |
| Any other vision model | any slug with image input from openrouter.ai/models |
| Fully local | `LLM_BASE_URL=http://localhost:11434/v1 LLM_MODEL=qwen2.5vl LLM_EXTRA_BODY={}` (Ollama) |
| OpenAI direct | `LLM_BASE_URL=https://api.openai.com/v1 MAX_TOKENS_PARAM=max_completion_tokens LLM_EXTRA_BODY={"reasoning_effort":"low"}` |

Two Claude 5.5 details are handled for you:
* Adaptive thinking is on by default, and thinking tokens count toward `max_tokens`.
  On OpenRouter the relay asks for `reasoning.effort = low` (with headroom in `MAX_TOKENS=1024`)
  to keep latency down.
* A non-default `temperature` returns an error, so the relay never sends one.

**Want a back-and-forth voice conversation with interruptions instead of comments?**
Put a realtime model (Gemini Live, OpenAI Realtime) behind LiveKit Agents with
`RoomOptions(video_input=True)`. The agent's video sampler then replaces this relay's gate.

---

## 4. Tuning the gate

Every frame only updates state. One worker per phone makes at most one LLM call at a
time, and always uses the newest frame. Stale frames are dropped, never queued.

| Variable | Default | Meaning |
|---|---|---|
| `NOVELTY_FRAC` | `0.01` | share of thumbnail pixels that must differ from the last frame the model saw |
| `MOTION_FRAC` | `0.003` | difference vs the previous frame that counts as "still moving" |
| `SETTLE_S` | `0.6` | quiet time before a moving screen counts as settled (raised automatically for slow senders) |
| `MAX_WAIT_S` | `5` | upper bound for screens that never settle (video, games) |
| `MIN_INTERVAL_S` | `2` | minimum time between calls per phone |
| `HISTORY` | `4` | recent answers fed back so the model doesn't repeat itself |
| `MAX_SIDE` | `1280` | long edge of the image sent to the model |

The prompt tells the model to answer `SKIP` when it has nothing useful to say. SKIPs are
never streamed or spoken. Server logs show frames, calls and skips per session, which is
what you watch while tuning.

**Cost.** Claude bills an image as ⌈w/28⌉ × ⌈h/28⌉ visual tokens. A 590×1280 frame comes
to about 1,000 tokens: roughly $0.0001 of input on Haiku 5.5, or $0.002 on Sonnet 5.5.

---

## 5. Protocol (for your own clients)

* `WS /ws?token=…` (or `Authorization: Bearer …`). Send binary JPEG/PNG frames.
  Send `{"type":"ask","text":"…"}` to ask a question, or `{"type":"reset"}` to clear the history.
  You receive JSON events: `hello`, `delta` (streamed text), `answer` `{text, mode, latency_ms}`,
  `skip`, `error`.
* `POST /snapshot?token=…[&q=…]` with the image as the body (raw or multipart).
  You get a plain-text answer back.

## 6. Privacy

Screens show other people's data: messages, emails, names. Keep the token secret and
always use TLS. The relay keeps frames in memory only and never writes them to disk.
Check your LLM provider's data-retention settings, especially if you process this data
under GDPR.

## What was tested

* The relay was tested end-to-end with a synthetic phone in mock mode: gating,
  conflation, SKIP suppression, MAX_WAIT, questions, auth and `/snapshot`.
* It was also tested through the real OpenAI SDK against a fake OpenAI-compatible SSE
  server. That covered request shape (no temperature, extra_body, base64 JPEG at
  1280 px), split `SK`+`IP` chunks, 500 errors with retry, and timeouts.
* The desktop client was tested in replay mode and with real capture under a virtual X
  display.
* The iOS code was reviewed but has not been compiled (see the note above).
