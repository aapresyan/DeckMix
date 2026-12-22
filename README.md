# DeckMix

A DJ app for macOS with two or four decks, in the style of rekordbox and made for the Pioneer DDJ-400.
It also works with just a mouse and keyboard. Written in Swift and SwiftUI, with its own audio engine.

## Features

- **Decks:** 2 or 4, with scrolling waveforms (3-band, blue or red), a CUE marker, and beat jumps from 1/32 to 128 beats
- **DDJ-400:** jog wheel scratching, backspin and track search, performance pads and button lights
- **Effects:** a filter with resonance and a reverb, each sent to deck 1, deck 2 or the master
- **Sampler:** 909-style drums on the right deck's pads, and a synth in A minor with octave shift on the left deck's
- **Library:** import from rekordbox or a rekordbox USB stick, or add your own music folders. Your music files are never changed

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
| `Sources/DeckMix/` | The app: decks, mixer, waveforms, audio engine (`Engine.swift`, `DSP.swift`, `Reverb.swift`, `Sampler.swift`), DDJ-400 MIDI (`MIDI.swift`) |
| `Resources/` | App icon and Lato fonts (SIL Open Font License, see `Fonts/FONTS-LICENSE.txt`) |
| `tools/` | rekordbox / USB import scripts and `make_icon.swift` (redraws the icon) |
| `build.sh` | Builds `DeckMix.app` |

## Design snapshots

`DeckMix --snapshot out.png` renders the decks and mixer to an image without opening a window, for checking the design:

```bash
.build/release/DeckMix --snapshot /tmp/deckmix.png
```
