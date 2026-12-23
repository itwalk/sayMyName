# Privacy

SayMyName is designed to be offline-first. It contains no analytics,
advertising SDK, crash-reporting SDK, account system, or transcription-history
database.

## Data processed locally

- Microphone samples are held in memory for the active recording and are not
  written to an audio file.
- Local ASR runs inside the SayMyName process through SenseVoice/sherpa-onnx or
  WhisperKit.
- By default the menu bar holds up to 20 recent transcripts in memory, including
  failed paste attempts. Quitting clears this in-memory history. Manual copies remain
  on the system pasteboard until replaced.
- The final text is placed on the system pasteboard temporarily to simulate
  Command-V. SayMyName attempts to restore the previous pasteboard contents
  after dispatch if the pasteboard is still unchanged. Transient markers
  request exclusion from clipboard history. Other apps can still read it.
- API keys are stored in macOS Keychain. Preferences such as endpoint, model,
  mode, and prompt are stored in UserDefaults.

## Optional LLM processing

In Always mode or when Smart mode selects the LLM, the locally
recognized draft and configured system prompt are sent to the user-configured
OpenAI-compatible endpoint. Audio is not sent to that endpoint by SayMyName.

The endpoint operator may retain or process requests according to its own
terms. Select **Local only** to keep transcription and post-processing on the
Mac. A loopback Ollama endpoint can also provide fully local refinement.

When refining, translating or rewriting text, the personal dictionary hint (terms and
replacement rules the user configured) is appended to the system prompt.

Local only overrides app templates and blocks new LLM calls, including
Test Connection. Switching modes cannot recall a request already sent.
Test Connection saves the key and uses fixed test text and a fixed prompt
without dictionary entries. Changing the base URL requires saving a key for
that URL. The app stores one key. Verify the endpoint before saving.
HTTPS is required except for loopback HTTP. Redirects are rejected.

The setup voice test uses local speech recognition without history, paste or LLM processing.
The app downloads SenseVoice and Silero VAD from GitHub after acceptance.
WhisperKit uses Hugging Face for its model downloads. Model hosts can see
network metadata such as IP address and requested model name.
Removing an app-managed model moves it to Trash. Shared caches and tokenizers
may remain on disk.
WhisperKit may contact its model host for metadata, tokenizers or downloads.
Local only controls LLM text requests.

Optional features send additional data:
- **Translate mode**, selected in the menu bar, sends the dictation transcript to the LLM endpoint with a
  translation instruction.
- **Selection rewrite** sends the selected text together with the spoken
  instruction. The selection is read through the Accessibility API (never via
  the clipboard), only after the user binds a rewrite shortcut and enables the
  feature, and it is re-verified before any text replaces it.

## Transcript history

Recent transcripts are kept in memory only (the latest 20, capped) and are
erased when the app quits; nothing is written to disk by default. Optionally,
the user can enable local-only persistence to an Application Support JSON file
with user-only permissions (0600). The app does not upload this file. It filters records on load and save by
retention policy (24 hours / 7 days / manual), and can be erased at any time
with "Clear All History". The personal dictionary (Application Support
dictionary.json, also 0600) stores only the terms and replacement rules the
user adds or imports. Profiles are stored in app-profiles.json. These files
are plaintext and may be backed up by the OS. Exported dictionaries are
separate copies. Clearing history does not clear the pasteboard or backups.

## System logs

SayMyName writes operational state transitions and hot-key events to Apple's
Unified Logging system for troubleshooting. It does not intentionally log
recorded audio, API keys, or transcript content.

## Permissions

- **Microphone** captures speech during dictation and the local voice test.
- **Input Monitoring** detects global modifier key transitions (Right Option, Right Command, Fn). It is not required for `Option + Space`, F5, or other shortcuts registered without an event tap.
- **Accessibility** injects the final text into the foreground application.

Report possible disclosures privately as described in [SECURITY.md](SECURITY.md). Do not include API keys, transcripts, or other private data in a
public issue.
