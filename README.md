# FlowDraft 🌊

A native macOS utility that captures live English audio from **any app on your Mac**
(Zoom, Chrome, Teams, etc. — or all of them at once), transcribes it with **Groq
Whisper**, translates it to **Bangla (Bengali)** with a fast Groq chat model, and
displays fluid subtitles — **labeled with the app each line came from** — on a
borderless, click-through, always-on-top floating panel.

Pick specific apps from the menu-bar **Audio Source** submenu, or turn on
**Auto-track all audio** to capture every running app that makes sound.

Built with Swift 6, SwiftUI, ScreenCaptureKit, AVFoundation, and modern
`async/await` concurrency.

---

## How it works

```
                    ┌─ AudioCaptureEngine (Zoom)  ─┐
ScreenCaptureKit ──▶├─ AudioCaptureEngine (Chrome)─┤▶ CaptureCoordinator ▶ GroqTranslationManager ▶ Overlay
 (one stream per     └─ AudioCaptureEngine (…)     ─┘  • merges tagged       • /audio/transcriptions  • per-source
  app — the OS pre-     • downmix → 16k mono           streams into one      • /chat/completions        labeled lines
  mixes any multi-      • ~2.5s WAV chunks             • discovers apps      • bounded concurrency     • borderless,
  app stream, so        • silence gate                • auto / explicit     • newest-wins PER SOURCE    click-through
  per-app = per-        • stamps chunk.source           selection                                       • always-on-top
  source attribution)
```

| File | Role |
|------|------|
| `AudioCaptureEngine.swift` | Captures **one app's** system audio (filtered by bundle id), slices it into ~2.5 s **16 kHz mono 16-bit WAV** chunks (with a silence gate), stamps each with its `AudioSource`, emits them on an `AsyncStream`. |
| `CaptureCoordinator.swift` | Resolves the selection (auto = all apps, capped; or an explicit set) to running apps, runs **one engine per app**, and merges their tagged streams into one. Also enumerates apps for the menu. |
| `WAVEncoder.swift` | Builds the canonical 44-byte RIFF/WAVE header; RMS silence helper. |
| `GroqTranslationManager.swift` | Whisper transcription → Llama translation, bounded-concurrency pipeline, **per-source** newest-wins publishing, crisp HTTP/error handling, retry/backoff. |
| `FloatingOverlayWindow.swift` | `NSPanel` subclass: borderless, transparent, click-through, `.floating` level. |
| `ContentView.swift` | The dark-capsule subtitle UI with legible Bengali text. |
| `AppModels.swift` | `AppConfig`, `AudioChunk`, status/error enums, the `@Observable` view model. |
| `FlowDraftApp.swift` | App entry + `AppDelegate`, menu-bar control (Start/Stop/Quit). |

---

## ⚠️ Important architecture notes (corrections to the naïve approach)

These were verified against current Groq docs and the macOS 26 SDK:

1. **Raw PCM can't be POSTed to Whisper.** ScreenCaptureKit hands you linear-PCM
   `CMSampleBuffer`s. Groq's `/audio/transcriptions` needs a real container, so each
   chunk is wrapped into a valid WAV (16 kHz mono — exactly Whisper's internal rate,
   which also shrinks the upload).
2. **Model IDs are current.** `whisper-large-v3-turbo` (fastest STT) and
   `llama-3.1-8b-instant` (fast chat). The originally-suggested **`llama3-8b-8192`
   was decommissioned (2025-08-30)** and would fail.
3. **System audio = Screen Recording, not Microphone.** Capturing the meeting via
   ScreenCaptureKit is gated by the **Screen Recording** TCC permission. There is
   **no** `NSScreenCaptureUsageDescription` Info.plist key — macOS prompts at runtime.
   The microphone key/entitlement only matter if you also capture the local mic.
4. **Groq bills a 10-second minimum per transcription request.** Short 2.5 s chunks
   are great for latency but each is billed as 10 s of audio. Raise
   `AppConfig.chunkDuration` (e.g. 5–8 s) to cut cost.

---

## Setup

### 1. Get a Groq API key
Create one at <https://console.groq.com/keys>.

### 2. Provide the key (never hardcoded)
Either set an environment variable for the scheme:

```
GROQ_API_KEY=gsk_...
```

…or create a config file:

```bash
mkdir -p ~/.flowdraft
echo "GROQ_API_KEY=gsk_your_key_here" > ~/.flowdraft/config
chmod 600 ~/.flowdraft/config
```

> In Xcode, set the env var under **Product ▸ Scheme ▸ Edit Scheme… ▸ Run ▸
> Arguments ▸ Environment Variables**.

### 3. Create the Xcode project

**Option A — XcodeGen (one command):**
```bash
brew install xcodegen
cd FlowDraft        # the repo root containing project.yml
xcodegen generate
open FlowDraft.xcodeproj
```

**Option B — by hand:**
1. Xcode ▸ New ▸ Project ▸ **macOS ▸ App** (SwiftUI, Swift). Name it `FlowDraft`.
2. Delete the generated `ContentView.swift`/`*App.swift`, then drag all files from
   `FlowDraft/` into the target.
3. Build settings: **Swift Language Version = 6**, **Strict Concurrency Checking =
   Complete**, **macOS Deployment Target = 14.0**.
4. **Signing & Capabilities:** enable **Hardened Runtime**; set the entitlements file
   to `FlowDraft/FlowDraft.entitlements`. Remove the App Sandbox capability (see note
   in the entitlements file).
5. Confirm `Info.plist` contains `LSUIElement = YES` and `NSMicrophoneUsageDescription`.

### 4. First run & permissions
1. Open whatever app you want translated (a Zoom meeting, a browser tab, etc.).
2. Launch FlowDraft. On first run macOS prompts for **Screen Recording** — approve it,
   then **relaunch** (macOS requires a relaunch after the first grant).
3. The 🌊 menu-bar icon controls **Start / Stop / Quit** and the **Audio Source** picker.
   Bangla subtitles appear in the floating capsule near the bottom of the screen, each
   line labeled with the app it came from.

### 5. Choosing what to capture (🌊 ▸ Audio Source)
- **Specific apps** — check one or more running apps (defaults to Zoom). Each gets its
  own capture stream and its own labeled subtitle line.
- **Auto-track all audio** — captures every running app that makes sound, up to
  `AppConfig.maxAutoSources` (default 6) to bound CPU. Silent apps cost nothing (the RMS
  gate suppresses them before any API call).
- Your choice is **persisted** and applied immediately — changing it while live restarts
  capture automatically.

> ⚠️ **Cost scales with talking apps.** Each app that's actually producing speech runs its
> own transcribe→translate pipeline, and Groq's **10 s minimum billing per request** applies
> per stream. Auto-track across several noisy apps multiplies usage; prefer an explicit
> selection to keep cost predictable.

---

## Tuning (`AppModels.swift` → `AppConfig`)

| Setting | Default | Notes |
|---------|---------|-------|
| `chunkDuration` | `2.5` s | Lower = snappier; higher = cheaper (10 s billing floor) & more context. |
| `transcriptionModel` | `whisper-large-v3-turbo` | Use `whisper-large-v3` for slightly higher accuracy. |
| `translationModel` | `llama-3.1-8b-instant` | Use `llama-3.3-70b-versatile` for better translation quality. |
| `maxConcurrentRequests` | `3` | In-flight transcribe+translate round-trips. |
| `silenceRMSThreshold` | `0.0045` | Raise to skip more quiet audio; lower to capture faint speech. |

---

## Troubleshooting

- **"Enable FlowDraft under Screen Recording…"** — Grant it in System Settings ▸
  Privacy & Security ▸ Screen Recording, then **relaunch**.
- **"No capturable apps are running"** — None of your selected apps are running. Open one,
  turn on **Auto-track all audio**, or pick a different app in 🌊 ▸ Audio Source.
- **401/403** — Bad/missing `GROQ_API_KEY`.
- **No subtitles but status is "Live"** — Make sure the **selected app** is actually
  playing audio through your Mac (FlowDraft captures each app's rendered output), the
  source isn't muted, and that app is checked under 🌊 ▸ Audio Source.
- **Subtitles lag** — Increase `maxConcurrentRequests`, or your network/Groq latency
  exceeds the chunk cadence. The pipeline always shows the newest finished line.

---

## Privacy

Audio is captured locally and sent to Groq only for transcription/translation. No data
is persisted by FlowDraft. Always disclose recording/translation to meeting participants
as required by your jurisdiction and Zoom's policies.
