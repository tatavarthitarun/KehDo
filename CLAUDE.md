# KehDo

Free Wispr Flow replacement for macOS: hold right Option, speak English or Hinglish, release, and cleaned-up text pastes into any app. Speech-to-text and cleanup run on Groq's free tier.

@AGENTS.md

## Commands
- Build: `./build.sh`
- Install + launch: `./build.sh install`
- Test: `swiftc` compile is the check for now; harness command lands in `docs/testing.md` on day 3.
- Timings log: `~/Library/Logs/KehDo/timings.jsonl` (one JSON line per dictation, no text)

## Layout
- `Sources/main.swift` — app delegate, menu, listening pill, the record → transcribe → clean → paste pipeline
- `Sources/Hotkey.swift` — `CGEventTap` hold-to-talk on bare right Option/Alt (paste) / right Control (note)
- `Sources/Recorder.swift` — `AVAudioEngine` → 16 kHz mono Int16, energy VAD trim, WAV encode
- `Sources/Groq.swift` — Whisper transcription + chat cleanup, cleanup prompt in `Prompts`
- `Sources/Output.swift` — paste with clipboard restore, LifeOS note writer, Keychain, timings log
- `harness/` — evaluation clips (gitignored) and the WER/latency runner

## Conventions
- API key only in the Keychain (`com.tatavarthitarun.KehDo`). Never in files, logs, or commands.
- Timings log holds lengths and milliseconds only, never transcript text.
- No GPL code (VoiceInk, FluidVoice). Handy (MIT) may be read for patterns, not copied.

## Traps
- Xcode license must be accepted (`sudo xcodebuild -license accept`) or `swiftc` and `git` fail.
- Ad-hoc signing changes the code hash every build, so macOS drops Accessibility/Input Monitoring. `build.sh` uses the `KehDo Dev` identity when present.

## Decisions
Architecture decisions live in `docs/adr/`. Read the relevant one before changing that area.
