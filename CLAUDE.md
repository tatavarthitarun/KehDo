# KehDo

Free Wispr Flow replacement for macOS: hold right Option, speak English or Hinglish, release, and cleaned-up text pastes into any app. Speech-to-text and cleanup run on Groq's free tier.

@AGENTS.md

## Commands
- Build: `./build.sh` (Swift package through `xcodebuild`; needs Rust and `xcodebuild -downloadComponent MetalToolchain`; the first run takes about 3 minutes)
- Local mode accuracy: `python3 harness/run.py --configs local` (uses no Groq quota)
- Install + launch: `./build.sh install`
- Test: a clean build is the check for now; harness command lands in `docs/testing.md` on day 3.
- Timings log: `~/Library/Logs/KehDo/timings.jsonl` (one JSON line per dictation, no text)

## Layout
- `Sources/main.swift` — app delegate, menu, listening pill, the record → transcribe → clean → paste pipeline
- `Sources/Hotkey.swift` — `CGEventTap` hold-to-talk on bare right Option/Alt (paste) / right Control (note); tap right Cmd or right Control (<0.35 s) = read aloud, Esc stops
- `Sources/Speaker.swift` — read aloud: selection (AX of frontmost app → synthetic Cmd-C → text copied in last 20 s via `ClipboardWatch`), Apple `AVSpeechSynthesizer` offline voice, routes to Gemini
- `Sources/GeminiSpeech.swift` — Gemini TTS: SSE-streamed 24 kHz PCM → `AVAudioEngine` + time-pitch; 4 free models chained, each skipped after a 429 until Google's `retryDelay`
- `Sources/Recorder.swift` — `AVAudioEngine` → 16 kHz mono Int16, energy VAD trim, WAV encode
- `Sources/Groq.swift` — Whisper transcription + chat cleanup, cleanup prompt in `Prompts`
- `Sources/Local.swift` — Local mode: TinyASR speech-to-text (C library, `Bridge.h`), memory check, `--local-eval`
- `Sources/Telugu.swift` — Telugu script → everyday Roman spelling, by rule
- `Sources/Gemma.swift` — on-device cleanup model on MLX: load, prompt cache, idle unload, download
- `Sources/Output.swift` — paste with clipboard restore, LifeOS note writer, Keychain, timings log
- `harness/` — evaluation clips (gitignored) and the WER/latency runner

## Conventions
- API keys only in the Keychain (service `com.tatavarthitarun.KehDo`, accounts `groq-api-key`, `gemini-api-key`). Never in files, logs, or commands.
- Timings log holds lengths and milliseconds only, never transcript text.
- No GPL code (VoiceInk, FluidVoice). Handy (MIT) may be read for patterns, not copied.

## Traps
- Gemini TTS models read any style instruction aloud and reject `systemInstruction` (400 "Developer instruction is not enabled"): send the text only.
- Gemini TTS free tier = 10 requests/day per model; one reading must stay one request (chunks ≤2,500 chars).
- Small cleanup model: no number results in `Prompts.cleanupTelugu` or its examples; it copied "3 gantalaki" into other sentences. Check any prompt change with unseen numbers.
- Groq free tier = 100 requests/day per model, shared by the harness and live dictation: a full harness run can block dictation for hours.
- Test Auto mode without spending quota: `defaults write com.tatavarthitarun.KehDo debugGroqFail -string 429` (or `offline`); `debugLowMemory -bool true` simulates short memory. Delete both after.
- Groq free tier caps uploads at 25 MB: clips over 10 min are chunked (`Recorder.splitWav`); failed clips are saved in `~/Library/Application Support/KehDo/failed` (menu: Retry Last Failed Recording).
- A stuck AirPods link sends pure zeros to every app (`sent_silence` in the timings log): reconnect the AirPods. Simulate with `defaults write com.tatavarthitarun.KehDo debugMicSilent -bool true`; delete it after.
- A Keychain password prompt (after a rebuild) turns on secure input, which blocks every key tap until it is answered.
- Xcode license must be accepted (`sudo xcodebuild -license accept`) or `xcodebuild` and `git` fail.
- Ad-hoc signing changes the code hash every build, so macOS drops Accessibility/Input Monitoring. `build.sh` uses the `KehDo Dev` identity when present.

## Decisions
Architecture decisions live in `docs/adr/`. Read the relevant one before changing that area.
