# DeckMix

A two-deck DJ app for macOS, in the style of rekordbox, made for the Pioneer DDJ-400 controller.
SwiftUI app built with Swift Package Manager; no Xcode project needed.

## Requirements

- macOS 14 (Sonoma) or later
- Xcode 15+ or the Xcode Command Line Tools (Swift 5.9+): `xcode-select --install`
- Optional: Python 3 with [pyrekordbox](https://github.com/dylanljones/pyrekordbox) to import a rekordbox library
- Optional: a Pioneer DDJ-400 (the app also works with mouse and keyboard)

## Build and run

```bash
git clone <this repo> ~/DeckMix
cd ~/DeckMix
./build.sh
open DeckMix.app
```

`build.sh` runs `swift build -c release`, puts the binary, fonts and icon into `DeckMix.app`
and signs it ad hoc so macOS will open it.

The app expects to live in `~/DeckMix` (it reads the library XML and the import tools from there).

For a quick debug build without the app bundle:

```bash
swift build
.build/debug/DeckMix
```

## Importing a rekordbox library (optional)

The import tools read **temporary copies** of rekordbox's databases; nothing of rekordbox's or on a USB stick is written.

```bash
cd ~/DeckMix/tools
python3 -m venv .venv
.venv/bin/pip install pyrekordbox numpy
```

- Local rekordbox 6/7 library → `~/DeckMix/rekordbox-library.xml`:
  ```bash
  ~/DeckMix/tools/.venv/bin/python ~/DeckMix/tools/rekordbox_export.py
  ```
- A rekordbox USB stick:
  ```bash
  ~/DeckMix/tools/.venv/bin/python ~/DeckMix/tools/usb_export.py /Volumes/STICK ~/DeckMix/usb/STICK.xml
  ```

The app can also run these itself once `tools/.venv` exists. The exported XML files are personal data and are not in the repo (see `.gitignore`).

## Layout

| Path | What it is |
|---|---|
| `Sources/DeckMix/` | The app: decks, mixer, waveforms, audio engine (`Engine.swift`, `DSP.swift`, `Reverb.swift`), DDJ-400 MIDI (`MIDI.swift`) |
| `Resources/` | App icon and Lato fonts (SIL Open Font License, see `Fonts/FONTS-LICENSE.txt`) |
| `tools/` | rekordbox / USB import scripts and `make_icon.swift` (redraws the icon) |
| `build.sh` | Builds `DeckMix.app` |

## Design snapshots

`DeckMix --snapshot out.png` renders the decks and mixer to an image without opening a window, for checking the design:

```bash
.build/release/DeckMix --snapshot /tmp/deckmix.png
```
