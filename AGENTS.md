# Instructions for AI coding agents

This file is for an AI assistant (Claude Code, OpenAI Codex / ChatGPT, Gemini CLI, Cursor, etc.) that a user asked to install, run, or adapt Taza Voice. The user may not be a programmer. Talk to them in their language, explain each step in plain words, and ask before anything that needs their password or changes system settings.

## What this is

Taza Voice is a macOS menu-bar app for voice dictation. Hold a key, speak, release: the text is pasted where the cursor is. Speech recognition runs locally with Whisper large-v3-turbo on Apple Silicon (MLX). It can also record calls (two tracks: user and other side) and sort transcripts into folders by topic. Text clean-up ("причесать") and call sorting run on a local LLM (Qwen3.5-4B, MLX) inside the same engine; the `claude` CLI is an optional fallback and is used for call summaries.

UI text and code comments are in Russian.

## Requirements (check first)

- Apple Silicon Mac (`uname -m` → `arm64`). Intel Macs are not supported (MLX).
- macOS 14.2+ (`sw_vers -productVersion`). Call recording uses Core Audio process taps from 14.2.
- Xcode Command Line Tools (`xcode-select -p`). Full Xcode is not needed.
- Homebrew is used to install `ffmpeg` if it is missing.
- Python 3.10+.
- ~3 GB free disk space, internet during install.

## Install

```bash
./setup.sh
```

It is idempotent: safe to run again after fixing a problem. What it does:

1. Checks the architecture, Command Line Tools, ffmpeg, Python.
2. Creates a venv at `~/.tazavoice/venv` and installs `mlx-whisper numpy scipy huggingface_hub`.
3. Downloads `mlx-community/whisper-large-v3-turbo` to `~/.tazavoice/models/whisper-large-v3-turbo`.
4. Optional (default yes, ~3 GB, needs 16 GB RAM to be comfortable): installs `mlx-lm` and downloads `mlx-community/Qwen3.5-4B-MLX-4bit` to `~/.tazavoice/models/llm/`. Skip with `TAZA_QWEN=0 ./setup.sh`. When stdin is a terminal it asks.
5. Runs `./build.sh`: `swift build -c release`, assembles `dist/TazaVoice.app`, signs it, installs to `/Applications/TazaVoice.app` and launches it.

If `xcode-select --install` pops up a dialog, the user must finish it, then run `./setup.sh` again.

## After install: permissions (the user must do this by hand)

macOS will ask, or the user grants them in System Settings → Privacy & Security:

- **Microphone**: dictation.
- **Accessibility**: global hotkey and pasting with ⌘V.
- **Screen & System Audio Recording**: only for call recording (to hear the other side). macOS asks to relaunch the app after this.

You cannot grant these from the terminal. Tell the user where to click. If `fn` opens the emoji picker: System Settings → Keyboard → "Press 🌐 key to" → "Do Nothing".

## Project layout

| Path | What |
|---|---|
| `Package.swift` | SwiftPM, one executable target `TazaVoice`, macOS 14 |
| `Sources/TazaVoice/App.swift` | app entry, menu-bar item and its SwiftUI panel |
| `Sources/TazaVoice/Dictation.swift` | hotkey (fn / right ⌥), recording, paste, floating pill UI, distributed-notification toggle `app.tazavoice.toggle` |
| `Sources/TazaVoice/Engine.swift` | starts `server.py` with the venv Python and talks to it over HTTP; recognition language is set here (`"language": "ru"`) |
| `Sources/TazaVoice/Meeting.swift` | call detection (which app took the mic), two-track recording, transcription, summaries via `claude -p` |
| `Sources/TazaVoice/Polish.swift` | text clean-up: local Qwen first (`Engine.llm`), `claude -p` fallback; contains the prompt and a sanity check |
| `Sources/TazaVoice/Store.swift` | settings, dictionary and replacements files, history, default dictionary (`defaultWords`) |
| `Sources/TazaVoice/Brand.swift` | colors, fonts, button styles |
| `Resources/server.py` | local engine on `127.0.0.1:47321`: `/dictate`, `/meeting` (mlx-whisper), `/llm` (Qwen via mlx-lm, optional), `/health` reports `llm: true` when Qwen is loaded. Rejects browser requests (Origin / Sec-Fetch-*) and foreign Host; writes transcripts only under `~/Documents/Taza Voice/Встречи`. All MLX work runs on one worker thread |
| `Resources/Fonts/` | Medeo font (SIL OFL) |
| `Info.plist` | bundle id `app.tazavoice`, `LSUIElement` (no Dock icon), usage descriptions |
| `build.sh` / `setup.sh` | build+install / install from scratch |

User data (not in the repo):

- `~/Library/Application Support/TazaVoice/dictionary.txt`: one word or phrase per line, passed to Whisper as a prompt.
- `~/Library/Application Support/TazaVoice/replacements.txt`: `heard = wanted` per line, applied after recognition.
- `~/Documents/Taza Voice/Встречи/`: call recordings and transcripts.
- `~/.tazavoice/`: venv and model.

## Common adaptations

- **Language**: in `Engine.swift` change `"language": "ru"` (two places) to another Whisper code or `""` for auto-detect. Also the warm-up call in `server.py` uses `language="ru"`; it only affects warm-up. Translate UI strings in `App.swift` / `Dictation.swift` if the user wants.
- **Default dictionary**: `Store.defaultWords`. Existing users keep their own `dictionary.txt`.
- **Another local model**: put any MLX chat model folder into `~/.tazavoice/models/llm/`. The menu shows a picker when there is more than one; the choice is stored in `~/.tazavoice/llm.txt` (folder name) and the engine restarts with it.
- **Call folders**: `~/Library/Application Support/TazaVoice/folders.txt`, one `Name: hint` per line, last line is the fallback. Code: `Meeting.classify` / `Meeting.move`, listing in `Store.reloadMeetings` (recursive).
- **Another LLM instead of Claude**: `Polish.swift` and `Meeting.swift` look for a `claude` binary and run `claude -p "<prompt>"`, reading stdout. Swap the binary path and arguments for any CLI that takes a prompt and prints text (e.g. `codex exec`, `gemini -p`, `ollama run <model>`). If no CLI is found, these features are simply hidden/skipped.
- **Hotkey**: chosen in the menu (fn or right ⌥); logic in `Dictation.swift`.
- **Other call apps**: lists of bundle ids and window titles near the top of `Meeting.swift`.

After any change run `./build.sh`.

## Gotchas

- `build.sh` **kills the running Taza Voice and its engine** (`pkill`) and replaces `/Applications/TazaVoice.app`. To only check that the code compiles, run `swift build -c release`.
- Ad-hoc signing (default, `TAZA_SIGN_ID` unset) means macOS may ask for Microphone / Accessibility again after each rebuild. With an Apple Development certificate: `TAZA_SIGN_ID="<SHA-1>" ./build.sh` (list with `security find-identity -v -p codesigning`).
- The model is stored in `~/.tazavoice/models`, not `~/.cache/huggingface`, because cleaner apps wipe caches. `server.py` sets `HF_HUB_OFFLINE=1`; if the local model is missing it falls back to the HF repo id, which needs internet once.
- Engine log: the app starts `server.py` itself; to debug, run it by hand: `~/.tazavoice/venv/bin/python Resources/server.py --port 47321` (quit the app first, or use another port).
- Do not commit user data files (dictionary, recordings) into the repo.
