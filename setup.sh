#!/bin/bash
# Creates the venv for the model process and builds the native Dictate.app.
# Usage: ./setup.sh   (re-run after editing Dictate.swift or transcriber.py, or after moving this folder).
# Needs python3.11 or 3.12, and Xcode Command Line Tools for swiftc and codesign.
set -euo pipefail
cd "$(dirname "$0")"
DIR="$(pwd)"

PY="$(command -v python3.12 || command -v python3.11 || true)"
[ -z "$PY" ] && { echo "Need python3.11 or 3.12 (brew install python@3.12)"; exit 1; }

# Create .venv once; later runs install into the existing one.
[ -d .venv ] || "$PY" -m venv .venv
.venv/bin/pip install -q --upgrade pip
.venv/bin/pip install -q -r requirements.txt

# Rebuild the app bundle from scratch every time.
APP="$DIR/Dictate.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# The app runs this bundled copy, so editing transcriber.py only takes effect (together with the app) on the next build.
cp transcriber.py "$APP/Contents/Resources/transcriber.py"
# Build for this Mac's architecture, targeting macOS 13 or later.
swiftc -O -target "$(uname -m)-apple-macos13" Dictate.swift -o "$APP/Contents/MacOS/Dictate"
# Info.plist: LSUIElement = menu bar only (no Dock icon); DictateHome = this folder, where the app finds .venv
# and config.json, so moving the folder needs a re-run.
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Dictate</string>
  <key>CFBundleIdentifier</key><string>local.dictate</string>
  <key>CFBundleExecutable</key><string>Dictate</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSEnvironment</key><dict><key>MallocSpaceEfficient</key><string>1</string></dict>
  <key>DictateHome</key><string>$DIR</string>
  <key>NSMicrophoneUsageDescription</key><string>Dictate records your voice while you hold the hotkey.</string>
</dict></plist>
PL
# Stable designated requirement so macOS permissions survive rebuilds.
codesign --force -s - -i local.dictate -r='designated => identifier "local.dictate"' "$APP"

# Download both small models now (English-only and multilingual) so the first dictation doesn't wait for them.
echo "Pre-downloading default model..."
.venv/bin/python -c "from faster_whisper import WhisperModel; [WhisperModel(m, device='cpu', compute_type='int8') for m in ('small.en', 'small')]"

echo
echo "Done. Launch with:  open \"$APP\""
echo "Then allow Microphone + Accessibility for Dictate in System Settings > Privacy & Security."
echo "Logs: ~/Library/Logs/Dictate.log"
