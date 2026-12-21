# Phadio

> **⚠️ Experimental Beta — Use at Your Own Risk**
>
> Phadio is early-stage experimental DJ & mix-preparation software for macOS (Apple Silicon). Features, DSP pipelines, session formats, and UI layouts are under active development. **Always keep backups of your audio library and test thoroughly before relying on it for a live set or final master.**

Native macOS pro-audio DJ workbench and automated transition studio built in pure Swift, SwiftUI, Metal, Accelerate/vDSP, CoreAudio, CoreMIDI, and CoreML — designed from the ground up for **Apple Silicon**.

---

## Powered by Apple Silicon, Neural Engine & Apple AI

Phadio runs **100% locally on your Mac** with zero cloud subscriptions, zero external Python runtime, and hardware-accelerated Apple frameworks throughout the audio and ML pipeline:

- **Apple Neural Engine + Metal GPU 4-Stem Separation (`CoreML` + `HTDemucs v4`)**
  - On-demand, offline separation into **Drums**, **Bass**, **Vocals**, and **Other** using `computeUnits = .all` (Apple Neural Engine + Metal GPU).
  - Runs at **~7.5× realtime on Apple M2** (a full 4:33 48 kHz track separates in ~36 seconds).
  - Bit-exact `.stems` disk cache reloads separated tracks in **~127 ms** on subsequent loads.
  - **100% bit-exact original audio** when all four stems are active (zero unnecessary DSP coloration, 64-bit summation, ~5 ms click-free de-click ramps on mute/solo with no locks or allocations on the audio thread).
- **Apple AI & On-Device ML Stack**
  - **`SoundAnalysis`**: Local musical/vocal and phrase texture scanning.
  - **`CreateML`**: On-device training of personal track intensity curves from your own taste.
  - **`FoundationModels`**: On-device Apple Intelligence mix assistant (when available on macOS).
- **Native macOS Pro-Audio Engine**
  - **64-bit `Double` `Accelerate` / `vDSP`** DSP pipeline, zero-phase Butterworth crossover filters, true-peak metering, and multi-resolution 3-band RGB waveform pyramids.
  - **`Metal`-backed `Canvas`** waveforms and responsive real-time metering.
  - **`CoreAudio`** dual-output routing (independent Master + isolated Headphone Cue bus).
  - **Native `CoreMIDI`** controller support with instant **MIDI Learn**.
  - **Rubber Band Library 4.0.0 (R3 Finer Engine)** compiled directly into the binary — no Homebrew or external dynamic libraries required.

---

## Screenshots

### Prepare Mode — Automated Transitions, Loop Fine-Tune, Per-Stem Fades & Rematch
![Phadio Prepare Mode](docs/screenshots/prepare.png)

### Intensity Curve — Set Energy Arc & Personal CreateML Trainer
![Phadio Intensity Curve](docs/screenshots/intensity.png)

### Live DJ Mode — Symmetrical Dual Decks, CoreML Stems, EQ Kill, Hot Cues & CoreMIDI
![Phadio Live DJ Mode](docs/screenshots/live.png)

### Set Player — Low-CPU Full Rack with VU, Oscilloscope, Spectrum & Phase Meters
![Phadio Set Player](docs/screenshots/setplayer.png)

---

## What's New in v0.1.0-beta.2

- **Loop Off (straight blend)** and **reverse loop / Forward→Reverse** transition modes, with fade-to-cut.
- **Loop Fine-Tune**: Start/End handles, millisecond micro-trim, per-transition *Earliest loop position* knob and Reset Loop.
- **Per-stem Fade Out/In** (64-bit raised-cosine masking) and a staggered **3-band Track A exit** (Bass → Highs → Mids).
- **Rematch within intensity** and **Re-Auto Mix whole queue**.
- **On-device AI transition memory** (persisted, up to 10,000 examples) feeding the Apple Intelligence mix assistant.
- **Set Player** window: low-CPU, display-synced VU, oscilloscope, spectrum and phase meters.
- **Live waveforms**: CoreAudio timestamp-locked playhead, sub-pixel bars and cached Retina tiles; jog platters mirrored toward the center mixer.
- **Local Transition API**: localhost-only, token-authenticated HTTP/JSON API for inspecting and live-tuning transitions (see below).
- **.phadio session Save/Load**, stem LRU cache, debounced session writes and many click/crackle fixes.

---

## Key Features

### Prepare Mode
- **Automated Beatgrid, Downbeat & Phrase/Loop Detection**: Finds clean rhythmic loops and aligns transitions to the integer sample.
- **Rubber Band R3 Time-Stretching**: Highest-quality R3 finer engine with 64-bit float internal headroom and −1 dBTP true-peak protection.
- **Stem-Assisted Transitions (CoreML)**: Optionally separate Track A and/or Track B and toggle/solo individual stems (*Drums, Bass, Vocals, Other*) across the transition zone — consistent across both preview playback and final export.
- **Intensity Curve & Personal Trainer**: Visualize set energy arc and train a local CreateML intensity model.
- **Lossless WAV Export**: Export full continuous playlists or individual transition excerpts while keeping untouched track regions bit-exact.

### Live DJ Mode
- **Dual Decks (A & B)** with 3-band RGB waveforms, beat-phase alignment indicator (`LOCKED` within ±0.03 beats), spinning jog platter (33⅓ RPM drag-scrub), and momentary pitch-bend (±3%).
- **Live 4-Stem Controls per Deck**: On-demand `Split stems` button with progress %, per-stem Mute and `Option+Click` Solo.
- **3-Band EQ + Instant EQ Kill (`K`)**: Kill Low/Mid/High bands without moving rotary knob positions.
- **18-Segment Peak-Hold VU Meters** with clickable `CLIP` LEDs on Deck A, Deck B, and Master.
- **4 Color-Coded Hot Cue Pads** per deck (persisted in session state and drawn on the waveform) plus playlist BPM `%` compatibility badges.
- **Lossless 24-bit Live Master Recorder**: Record directly from the Master bus to native-rate 24-bit PCM WAV in `~/Music/Phadio-recordings/`.
- **Native CoreMIDI** with MIDI Learn popover.
- **Instant Bilingual UI (`NO | EN`)**: Defaults to English; switch live between English and Norwegian from the top bar or menu bar without restarting.

---

## Local Transition API

Phadio can expose a small HTTP/JSON API so external tools, scripts or AI agents can inspect each transition bar by bar (A-outro / B-intro "portraits": low, percussive and melodic levels in dB, vocal presence and a tag per bar) and live-tune transitions in Prepare mode.

**Binding & security**
- Listens only on **127.0.0.1:47821** (loopback-only, Network.framework listener, zero idle CPU).
- Every request needs **Authorization: Bearer <token>**. The 256-bit random token is stored in ~/Library/Application Support/Phadio/api.json (file mode 0600) and checked in constant time; wrong or missing token → 401.
- Enable/disable via the **Local API** menu; **Rotate API Token** issues a new token. Request bodies are capped at 256 KB.
- Strictly transitions-only: there are no endpoints that delete or write your audio files.

**Endpoints**

| Method | Path | Purpose |
|---|---|---|
| GET | /v1/health | ok, app, pid, port |
| GET | /v1/state | tracks, transition summaries, selectedIndex |
| GET | /v1/transition/:index | parameters, plan, context, aOutroBars, bIntroBars |
| PATCH | /v1/transition/:index | change transition parameters (JSON body) |
| POST | /v1/transition/:index/select | select transition in the UI |
| POST | /v1/transition/:index/audition | audition the transition |

**Key PATCH fields** (null resets a field to automatic): loopDisabled, loopStartBeat, loopBars (1/2/4), loopReverseMode (off / reverse / forwardThenReverse), loopStartTrimMs and loopEndTrimMs (±500 ms), bEntryBeat, rampBars (0–16), bassSwapBeat, aCutFinishBeat, staggeredEQExit, teaserDisabled (true turns off the drum teaser on B), aLoopLowpass (true low-passes the A loop), aTransitionStems / bTransitionStems ({drums, bass, vocals, other} booleans), aFaderDB and bGainDB (−24…+12 dB), plus reset (true), clear (array of field names), select and audition (booleans). Unknown fields → 400.

~~~bash
curl -s -X PATCH http://127.0.0.1:47821/v1/transition/3 \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"loopBars": 2, "rampBars": 8, "audition": true}'
~~~

---

## Building from Source

### Requirements
- **macOS 14.0+** on **Apple Silicon** (M1 / M2 / M3 / M4 recommended for Neural Engine & Metal acceleration)
- **Xcode** or **Xcode Command Line Tools** (`xcode-select --install`) — no Homebrew or Python required

### Build & Package
```bash
# Build release binary
swift build -c release --product Phadio

# Or build a self-contained macOS .app bundle in dist/Phadio.app
./scripts/build_app.sh
```

### Run Unit Tests
```bash
swift test
```

---

## Optional: Installing the CoreML 4-Stem Model (`HTDemucs_CoreML`)

Stem separation is **completely optional** — Phadio builds and runs without it. To enable on-demand Neural Engine 4-stem separation:

1. Obtain the MIT-licensed CoreML conversion of Meta's HTDemucs v4 from HuggingFace: [`dexxdean/htdemucs-coreml`](https://huggingface.co/dexxdean/htdemucs-coreml) (`HTDemucs_CoreML.mlpackage` or compiled `.mlmodelc`).
2. If you downloaded an `.mlpackage`, compile it once with Xcode's `coremlc`:
   ```bash
   xcrun coremlc compile HTDemucs_CoreML.mlpackage \
     "$HOME/Library/Application Support/Phadio/models/"
   ```
3. Verify the compiled bundle exists at:
   ```
   ~/Library/Application Support/Phadio/models/HTDemucs_CoreML.mlmodelc
   ```

Once placed there, clicking **Split stems** / **Del stems** on any deck or transition will automatically run CoreML on Apple Neural Engine + Metal GPU and cache the stems locally.

---

## Third-Party Attribution

- **Rubber Band Library 4.0.0** — Copyright © 2007–2024 Particular Programs Ltd., licensed under **GPL-2.0-or-later** (see `Vendor/rubberband/COPYING` and `Vendor/rubberband/UPSTREAM.txt`).
- **HTDemucs v4** (optional external CoreML model) — Meta Research, **MIT License**; CoreML export via `dexxdean/htdemucs-coreml`.

---

## Disclaimer

This software is provided as an **experimental beta**, **"as is"**, without warranty of any kind. Use at your own risk.
