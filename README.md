# DeckMix

A DJ app for macOS with two or four decks, in the style of rekordbox and made for the Pioneer DDJ-400
and DDJ-FLX4, one or both at once.
It also works with just a mouse and keyboard. Written in Swift and SwiftUI, with its own audio engine.

## Features

- **Decks:** 2 or 4, with scrolling waveforms (3-band, blue or red), a CUE marker, and beat jumps from 1/32 to 128 beats
- **Controllers:** jog wheel scratching, backspin and track search, performance pads and button lights on the DDJ-400 and DDJ-FLX4
- **Two controllers:** each gets two decks and its own side of the screen, with its own browser, filter, effect and headphone cue
- **EQ:** four bands per deck (LO, LO MID, HI MID, HI), with full kill on LO and HI
- **Effects:** a filter with resonance, and a send effect: plate, room, spring and hall reverbs, beat-synced echo, ping pong and dub delays, flanger and phaser
- **Recording:** the whole set as a 24-bit WAV file
- **Sampler:** 909-style drums on the right deck's pads, and a synth in A minor with octave shift on the left deck's
- **Library:** import from rekordbox or a rekordbox USB stick, or add your own music folders. Your music files are never changed

## Requirements

- macOS 14 (Sonoma) or later
- Xcode 15+ or the Xcode Command Line Tools (Swift 5.9+): `xcode-select --install`
- Optional: Python 3 with [pyrekordbox](https://github.com/dylanljones/pyrekordbox) to import a rekordbox library
- Optional: a Pioneer DDJ-400 and/or DDJ-FLX4 (the app also works with mouse and keyboard)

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
| `Sources/DeckMix/` | The app: decks, mixer, waveforms, audio engine (`Engine.swift`, `DSP.swift`, `Reverb.swift`, `SendFX.swift`, `Sampler.swift`, `Recorder.swift`), controller MIDI (`MIDI.swift`) |
| `Resources/` | App icon and Lato fonts (SIL Open Font License, see `Fonts/FONTS-LICENSE.txt`) |
| `tools/` | rekordbox / USB import scripts and `make_icon.swift` (redraws the icon) |
| `build.sh` | Builds `DeckMix.app` |

## Design snapshots

`DeckMix --snapshot out.png` renders the decks and mixer to an image without opening a window, for checking the design:

```bash
.build/release/DeckMix --snapshot /tmp/deckmix.png
```
