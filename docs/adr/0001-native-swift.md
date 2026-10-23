# 0001 — Native Swift menu-bar app, built from scratch

Date: 2026-10-23 · Status: accepted

## Context

KehDo needs a system-wide hold-to-talk hotkey, microphone capture, two HTTPS calls (speech-to-text, LLM cleanup) and text insertion into whatever app is focused. Mac only.

## Options

1. **Fork Handy** (MIT, Rust + Tauri + React). Already has hotkeys, local Whisper/Parakeet, and LLM post-processing including a Groq provider. Fastest route, but most of the work would be someone else's, and the stack is three languages the author does not use day to day.
2. **Native Swift, from scratch.** One language, close to Kotlin; tiny binary; direct access to `CGEventTap`, `AVAudioEngine`, `NSPasteboard`, Keychain. More code to write.

## Decision

Option 2. Handy is read for patterns only (MIT allows it); no code is copied. GPL projects (VoiceInk, FluidVoice) are not read for code, to keep KehDo MIT.

## Consequences

- Built with `swiftc` from `build.sh`, no Xcode project, ad-hoc signed — same pattern as LifeLens.
- Speech and cleanup run on Groq's free tier by default; an on-device mode is a later option, not a rewrite.
- Ad-hoc signing means Accessibility/Microphone permissions may need re-granting after rebuilds; a stable self-signed identity fixes that if it becomes painful.
