<p align="center">
  <img src="assets/banner.svg" alt="Dictate: free, offline push-to-talk dictation for macOS" width="100%">
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4ADE80?style=flat-square" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-E9ECEE?style=flat-square&logo=apple&logoColor=white" alt="macOS 13 or later">
  <img src="https://img.shields.io/badge/runs-100%25%20offline-4ADE80?style=flat-square" alt="runs fully offline">
  <img src="https://img.shields.io/badge/Swift-menu%20bar%20app-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift">
  <img src="https://img.shields.io/badge/Python-3.12-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.12">
  <img src="https://img.shields.io/badge/faster--whisper-on%20device-7DD3FC?style=flat-square" alt="faster-whisper on device">
</p>

<p align="center">
  <b>Talk instead of type, in any app on your Mac.</b><br>
  Hold a key, speak, let go. Whisper runs on your Mac, so your voice never leaves it.
</p>

<p align="center">
  <a href="#install">Install</a> · <a href="#usage">Usage</a> · <a href="#how-it-stays-fast">How it stays fast</a> · <a href="#configuration">Configuration</a> · <a href="#troubleshooting">Troubleshooting</a>
</p>

<p align="center">
  <img src="assets/demo.gif" alt="Demo: holding Control and speaking into a chat app; a Hinglish reply and an English reply are pasted and sent" width="100%">
</p>

## The problem it solves
Typing long messages, prompts and emails is slow. Cloud dictation apps are fast, but they process your voice on remote servers and often charge a subscription. Built-in dictation can struggle with Indian English, Hinglish and the names you actually use at work.

Dictate is a free, offline, open-source alternative to cloud dictation apps like Wispr Flow. It runs [faster-whisper](https://github.com/SYSTRAN/faster-whisper) on your own Mac:
- **Private by design.** Audio never leaves your machine, and it works with no internet once the models are downloaded.
- **One key, any app.** Hold a key, speak, let go, and the text lands in whatever app has focus.
- **Speaks your language.** English (US and India), Hindi, and Hinglish written in English letters, plus a custom word list for names and jargon.
- **Fast on long dictations.** It transcribes while you talk, so text appears about 1 s after you let go, even after a 2-minute dictation.
- **Light.** The app idles at about 15 MB. The model loads only when you press the key and exits when you stop using it.

**Hold Left Control → speak → release.** The text is pasted into whatever app has focus. Pressing Return afterwards is optional.

- [Requirements](#requirements)
- [Install](#install)
- [Usage](#usage)
- [Configuration](#configuration)
- [Updating](#updating)
- [Uninstall](#uninstall)
- [Project structure](#project-structure)
- [Troubleshooting](#troubleshooting)
- [How it stays light](#how-it-stays-light) · [How it stays fast](#how-it-stays-fast)

## Requirements
- **macOS 13 (Ventura) or later.** `setup.sh` builds for `macos13`, and "Start at login" uses `SMAppService`, which needs macOS 13.
- **A Mac of either architecture.** The app is compiled for the Mac it's built on (`uname -m`). The timings in this README were measured on Apple Silicon (MacBook Air M4).
- **Xcode Command Line Tools**, for `swiftc` and `codesign` (`xcode-select --install`).
- **Python 3.11 or 3.12**, available as `python3.12` or `python3.11` (3.12 is preferred). If neither is found, `setup.sh` stops and suggests `brew install python@3.12`.
- **Internet access during setup**, to install `faster-whisper` and `numpy` and to download the `small` and `small.en` models. A model you pick later from the menu is downloaded the first time it's used.

## Install
```bash
./setup.sh          # venv for the model, builds the native Dictate.app, downloads small / small.en
open Dictate.app    # 🎙 appears in the menu bar
```
What `setup.sh` does:
1. Creates `.venv` with Python 3.12 (or 3.11) and installs `requirements.txt` into it. An existing `.venv` is reused.
2. Builds `Dictate.app` from scratch: copies `transcriber.py` into `Contents/Resources/`, compiles `Dictate.swift`, and writes `Info.plist` (menu bar only, no Dock icon).
3. Signs the app ad hoc with the fixed identifier `local.dictate`, so macOS keeps its permissions across rebuilds.
4. Downloads the `small.en` and `small` models so the first dictation doesn't wait for them.

The app records the project folder's path at build time and runs the model with that folder's `.venv` Python, so keep the folder where it is (or re-run `./setup.sh` after moving it).

The first time it runs, allow these for **Dictate**: Documents folder access, Microphone, and Accessibility (System Settings → Privacy & Security).
- **Microphone**: asked for at launch. It's needed to record.
- **Accessibility**: needed for the global hotkey and for pasting/typing into other apps. Until it's granted the menu bar shows ⚠️; the app checks again every second, so it starts working once you allow it, without a relaunch.
- **Documents folder access**: the app reads `.venv` and `config.json` from the project folder, so macOS asks for this when that folder is inside Documents.

## Usage
Hold the hotkey (Left Control by default), speak, and let go. While you hold it, 🔴 shows in the menu bar; after you let go, ✍️ shows until the text is pasted.

- Presses shorter than 0.3 s are ignored, so a quick tap of Control does nothing.
- If you press the hotkey together with another key (for example Ctrl+C), or click while holding it (Ctrl-click), the recording is cancelled, so your normal shortcuts still work.
- A single dictation records at most 10 minutes; audio after that is dropped, so a stuck key can't record forever.
- The model process starts when you first press the hotkey (it loads while you talk), or at launch with **Keep model in memory: Always**, and exits after the **Keep model in memory** time.

### Menu bar
🎙 ready · 🔴 listening · ✍️ transcribing · ⌨️ waiting for a new hotkey · ⚠️ needs Accessibility

- **Hotkey**: click it, then press any modifier (L/R Ctrl/Cmd/Option/Shift, Fn) or an F-key.
- **Submit (press Return) on release**
- **Type while speaking**: off by default. Types each phrase into the focused app as soon as it's transcribed, instead of pasting everything on release. See [Type while speaking](#type-while-speaking).
- **Language**: Auto-detect (English or Hindi), English (India), English (US), Hindi. English (India) adds a little Indian office-English context, so "ASAP", "FYI", "PFA", "EOD", "lakh", "crore" come out right instead of "is up" and "Fiyafedi"; Auto-detect uses it for English too. English (US) uses the English-only weights.
- **Write Hindi in**: English letters (Hinglish, the default) or Devanagari (हिंदी). Applies whenever the language is Hindi, chosen or auto-detected. Hinglish is written the way people type in chats ("kal meeting hai, please slides bhej dena"); English words stay English and nothing is translated.
- **Custom words…**: opens `~/Library/Application Support/Dictate/words.txt`. Put one name or term per line (`#` starts a comment), such as LaFetch or GoKwik, and Whisper spells them that way from the next dictation on. It reads up to 40 terms and skips this in Devanagari mode.
- **Model**: tiny / base / small / medium / large-v3-turbo
- **Processor**: CPU (int8, least memory) or GPU (Metal, fastest)
- **Keep model in memory**: 1 / 5 / 30 minutes or Always
- **Start at login**

### Type while speaking
With this on, each phrase is typed into the focused app while you're still talking, about 1 to 1.5 s after you pause. When you let go, only the last phrase is typed, and then Return is pressed if Submit is on. The words are the same as with it off (the same phrases are transcribed with the same context; only when they appear changes).
- The text is typed as keystrokes, not pasted, so your clipboard isn't touched. The held Control key doesn't turn it into shortcuts.
- Text that's already typed isn't corrected later. Dictate never deletes what it typed.
- If you switch to another app while talking, typing stops there, and everything not typed yet is pasted into the app that has focus when you let go.
- Cancelling (Ctrl+another key, or a click) stops the recording and drops what wasn't transcribed yet. Text that's already typed stays.
- A few apps (some games, remote desktop and VM windows) ignore typed unicode keystrokes. Turn it off for those.

When pasting (Type while speaking off), Dictate puts the text on the clipboard, presses Cmd+V, and then puts back whatever was on the clipboard before, unless something else has been copied in the meantime.

## Configuration
`config.json` in the project folder holds the settings and is written by the menu. It is not tracked by git. If it doesn't exist, the app starts with the defaults below and creates the file the first time you change a setting from the menu (any option except Start at login, including choosing a new hotkey).

| Key | Default | Values |
|---|---|---|
| `hotkey_keycode` | `59` (Left Control) | macOS virtual keycode; set it with **Hotkey** in the menu |
| `model` | `"small"` | `tiny`, `base`, `small`, `medium`, `large-v3-turbo` |
| `language` | `"en"` (English (US)) | `null` (Auto-detect), `"en-IN"`, `"en"`, `"hi"`; anything else falls back to Auto-detect |
| `hindi_script` | `"latin"` | `"latin"` (Hinglish) or `"devanagari"` |
| `device` | `"cpu"` | `"cpu"` or `"mps"` (GPU) |
| `submit` | `true` | press Return after the text |
| `live_typing` | `false` | Type while speaking |
| `keep_loaded_minutes` | `5` | minutes before the model process exits; `0` = Always |

The app reads `config.json` only at launch, so if you edit it by hand, quit Dictate first and reopen it afterwards. With English (US) and `tiny`/`base`/`small`/`medium`, the English-only `.en` weights are used.

Custom words live separately in `~/Library/Application Support/Dictate/words.txt`, created with a few example terms the first time you choose **Custom words…**. The model process re-reads it at the start of each dictation.

## Updating
After pulling changes (or editing `Dictate.swift` or `transcriber.py` yourself), quit Dictate from its menu and run:
```bash
./setup.sh
open Dictate.app
```
`./setup.sh` builds `Dictate.app` and copies `transcriber.py` into it (`Dictate.app/Contents/Resources/`); the app runs that bundled copy with the project's `.venv` Python. Editing `Dictate.swift` or `transcriber.py` therefore changes nothing until you re-run `./setup.sh`, which deploys both together; your permissions are kept. The two also check a protocol version when they start talking, so a mismatched pair fails at once (logged in `Dictate.log`) instead of hanging.

`setup.sh` reuses the existing `.venv` and installs only what's missing. To also upgrade the Python packages, run `.venv/bin/pip install -U -r requirements.txt`.

## Uninstall
1. In the Dictate menu, turn off **Start at login** (or remove Dictate under System Settings → General → Login Items), then choose **Quit**.
2. Delete the project folder. `Dictate.app`, `.venv` and `config.json` all live inside it.
3. Delete the custom words and the log:
   ```bash
   rm -rf ~/Library/Application\ Support/Dictate
   rm -f ~/Library/Logs/Dictate.log
   ```
4. Optionally remove Dictate from Microphone and Accessibility in System Settings → Privacy & Security, or reset them with `tccutil reset All local.dictate`.
5. The Whisper models are downloaded by faster-whisper to its default model cache (the Hugging Face Hub cache); this project doesn't change that location. Delete the downloaded models there if you want the space back.

## Project structure
| File | Purpose |
|---|---|
| `Dictate.swift` | The native menu bar app: menu, global hotkey (event tap), microphone, starting/stopping the model process, pasting and typing. |
| `transcriber.py` | The model process: reads audio and commands as JSON lines on stdin, transcribes with faster-whisper, replies on stdout. |
| `setup.sh` | Creates `.venv`, builds and signs `Dictate.app`, and downloads the default models. |
| `requirements.txt` | Python packages for the model process (`faster-whisper`, `numpy`). |
| `.gitignore` | Keeps `.venv`, `Dictate.app`, `config.json` and logs out of git. |

Created locally (not in git): `.venv/`, `Dictate.app/`, `config.json`.

## Troubleshooting
Everything goes to `~/Library/Logs/Dictate.log`: app messages start with `[dictate]`, model process messages with `[transcriber]`. The log is emptied at launch once it's over 1 MB.

- **⚠️ in the menu bar**: Accessibility isn't granted. Allow Dictate in System Settings → Privacy & Security → Accessibility; the hotkey starts working within a second.
- **Nothing is recorded** (`no microphone available` or `mic failed` in the log): check that Dictate is allowed under Microphone and that an input device is connected. When the input device changes (for example AirPods connect), the log shows `audio device changed; rebuilding the mic engine` and the next press uses the new device.
- **`protocol mismatch` in the log**: the app and `transcriber.py` come from different builds. Re-run `./setup.sh`.
- **`transcriber.py missing from the app bundle`** or **`can't start transcriber`**: the app bundle or the project's `.venv` is missing or was moved. Re-run `./setup.sh` from the project folder.
- **`transcriber timed out`**: the model process stopped answering and was killed; the next press starts a fresh one.
- **`mps failed (...), using cpu`**: the GPU option couldn't load, so the model runs on the CPU instead.
- **A recording stops when you press another key or click**: this is the cancel behaviour described in [Usage](#usage).
- **Typed text doesn't appear in some apps**: turn off **Type while speaking** (see above).

## How it stays light
| Part | What it does | Memory |
|---|---|---|
| `Dictate.swift` → Dictate.app | Native menu bar app, keyboard hook, mic, paste. Always running, event-driven, no polling. | ~15 MB, 0% CPU |
| `transcriber.py` | faster-whisper. Starts when you press the hotkey, loads the model and transcribes while you talk. Exits after the idle timeout. | `small` on CPU: 290 to 340 MB · on GPU: ~590 MB |

Other tricks:
- The model process runs with `MallocLargeCache=0` and `MallocSpaceEfficient=1`. These make macOS's allocator hand the model-loading buffers back to the system: about 1 GB drops to about 290 MB on CPU, with no speed loss.
- Decoding uses greedy search (beam 1), which is about 25% faster than beam 5 and gave identical text in tests.
- A 1-second warm-up pass runs while you're still speaking, so the first transcription isn't slower than the rest.
- The mic records at its native rate and is fully released when you let go. The app streams the audio to the model process in half-second blocks and keeps no recording of its own; resampling to 16 kHz happens in the model process.

Hinglish works by decoding Hindi as English after a short romanized-Hindi prompt, which makes Whisper write Hindi in Latin letters. It is more accurate than converting Devanagari output, and as fast as English. With **Hindi + Hinglish**, English and mixed sentences also come out right, so it's the fastest choice if you switch between the two; Auto-detect adds a language-detection pass (about 0.8 s) on the first phrase, usually while you are still talking.

## How it stays fast
Transcribing a whole recording after you let go takes time in proportion to its length: about 5 s for a minute and about 10 to 13 s for two minutes with `small` on CPU. So Dictate transcribes while you talk instead:
- Each time you pause for at least 0.25 s after 4 s or more of speech, the finished phrase is transcribed in the background. When you let go, only the last phrase is left.
- Auto-detect decides the language once, on the first phrase, and keeps it for the rest of the dictation.
- Each phrase gets the text before it as context, as a whole-clip pass would, so the words match transcribing the whole recording (0 to 6 of 323 words differed in English tests; Hinglish differed only in spelling variants).
- The model uses 6 CPU threads: as fast as all 10 on a quiet Mac, and much steadier when other apps are busy.

Time from release to pasted text with `small` on CPU (measured on a MacBook Air M4):

| Dictation | Before | Now |
|---|---|---|
| 5 s | ~1.0 s (Auto-detect ~2.4 s) | ~1.0 s |
| 30 s | ~3.3 s (Auto-detect ~4.7 s) | ~1.2 s |
| 60 s | ~5.4 s (Auto-detect ~7.0 s) | ~1.1 to 1.5 s |
| 2 min | ~10 to 13 s | ~1.0 to 1.4 s |

The GPU option takes about 0.7 s. If something else keeps the CPU busy (a big build, another model), it can take longer.

## Acknowledgements
- [faster-whisper](https://github.com/SYSTRAN/faster-whisper) (MIT) and [CTranslate2](https://github.com/OpenNMT/CTranslate2) (MIT) run the model.
- [Whisper](https://github.com/openai/whisper) model weights by OpenAI (MIT).

## Contributing
Issues and pull requests are welcome. For bugs, include the relevant lines from `~/Library/Logs/Dictate.log`, your Mac model and your macOS version.

## Disclaimer and trademarks
Dictate is provided as is, without warranty of any kind (see [LICENSE](LICENSE)).

Wispr Flow is a trademark of its respective owner. Apple, Mac and macOS are trademarks of Apple Inc. Dictate is an independent project. It is not affiliated with, endorsed by or sponsored by Wispr, Apple or the makers of any product named here. Other product names appear only to describe what Dictate can be used instead of.

## License
[MIT](LICENSE) © 2026 Uday Arora
