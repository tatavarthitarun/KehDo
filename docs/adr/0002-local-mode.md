# 0002 — Local mode: TinyASR and Gemma 4 inside the app

Date: 2026-12-31 · Status: accepted, released in 1.2.0

## Context

Groq's free tier allows 100 Whisper requests a day and needs internet. When either runs out, dictation stops. An on-device path was left open in ADR 0001.

## Options

- **Speech-to-text:** TinyASR (Telegram, Apache-2.0, about 80 MB for English and Hindi, C API). Local Whisper large-v3 is about 3 GB.
- **Cleanup:** measured on the 41 clips with TinyASR's text as input. Share of words wrong: Gemma 4 E4B QAT 10%, Gemma 4 E2B 18.9%, Gemma 3 4B 22.2%, Qwen 3.5 4B 28.7%. The Groq setup scored 10.3% on 2026-10-24.
- **Running the cleanup model:** Ollama worked (9.5%, 5.4 GB of memory) but every user would need a second app running. MLX Swift runs inside KehDo (10.0%, 4.8 GB, same speed).

## Decision

- TinyASR is linked into the app and pinned to one commit (`tools/fetch-tinyasr.sh`).
- Gemma 4 E4B QAT runs through MLX Swift. The model (5.4 GB) is downloaded from Settings, pinned to one revision and checked by SHA-256.
- Three modes: Online (default, never loads a local model), Auto (Groq, then this Mac), Local (never calls Groq).
- The cleanup model starts loading on key press and leaves memory after 5 idle minutes. When free memory is short, the raw text is pasted.
- The Hindi speech model always runs first. If it writes no Devanagari, the speech was all English and the English model redoes it. TinyASR's own language detector was tried for this and dropped: it sent 14 of 45 mixed recordings to the English model, which silently skips Hindi words. The Devanagari rule got all 86 test recordings right.

- Language is a setting: Hindi + English (default), Telugu + English, or Auto. Each speech model hears the other Indian language as nonsense, so Auto splits at pauses and picks one per phrase with TinyASR's detector (16 of 16 joined test recordings right). Hindi and Telugu inside one sentence cannot work this way. Telugu script is turned into Roman letters by rule (`Sources/Telugu.swift`), because the cleanup model misspelled words when it did this itself. Hindi stays with the model: its spelling drops vowels that rules cannot predict well.

- Listening and cleaning are chosen separately. TinyASR with Groq cleanup keeps the voice on the Mac, needs no Whisper quota and no 5 GB model; Whisper stays available because it hears technical English better.

## Consequences

- KehDo now needs macOS 14 and Apple silicon.
- The build moved from `swiftc` to a Swift package built by `xcodebuild`, because MLX has Metal shaders. It needs Rust and Xcode's Metal Toolchain, and a clean build takes about 3 minutes.
- The app grows to about 111 MB, without the downloaded model.
- English is weaker than on Groq, mostly from TinyASR mishearing technical words.
