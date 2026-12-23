# Changelog

All notable changes to this project will be documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project intends to follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- First-run setup in English and Simplified Chinese, including a local voice test and optional provider presets.
- App-managed SenseVoice and WhisperKit downloads with progress, retry and removal. Medium and Large v3 Turbo options for WhisperKit.

- Native macOS menu-bar voice input with configurable push-to-talk (Right Option by default).
- Offline SenseVoice Small and optional WhisperKit recognition engines.
- Smart or always-on OpenAI-compatible LLM refinement with local fallback.
- Temporary-pasteboard text injection and a bottom-screen status overlay.
- Keychain storage for the LLM API key.

- Personal dictionary, optional local history, per-app styles and segmented long recordings.
- Translation and opt-in experimental voice rewrite of selected text. Translation targets include English, Japanese, Simplified Chinese and German.

### Fixed

- SenseVoice processes one 512-sample Silero window at a time. Long recordings retain audio between detected speech ranges. An extra shortcut press during transcription no longer cancels pending output.

- The audio buffer now respects the recording duration chosen by the engine, including recordings beyond one minute.

### Security

- Audio stays in memory. Transcript persistence is opt-in.
- Local only takes precedence over app templates. Connection probes omit user prompts and vocabulary.
- LLM requests block redirects. Changing endpoints requires saving a key for the new URL.
- Local dictionary, profile and history writes use private temporary files and atomic replacement.
