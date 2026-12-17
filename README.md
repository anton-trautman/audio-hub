# Audio Hub

Play whatever your Mac is playing on several output devices at once — say, the
built-in speakers and a Bluetooth speaker — with a separate delay for each
device, so they sound in sync instead of echoing each other.

It works with any app (Spotify, Apple Music, VLC, a browser): Audio Hub captures
the system audio itself, so nothing has to be configured per player.

- Pick the source: the whole system, or one app — so music goes to every
  speaker while notification sounds stay where they were.
- Tick the outputs you want, drag a slider to delay a device.
- Or press **Calibrate with microphone** and let it measure the delays for you.
- A small mixer: one master volume that follows the Mac's volume keys, plus a
  volume fader and a three-band EQ for every device.
- No drivers, no kernel extensions, no third-party dependencies.

## Requirements

- macOS 14.2 or later (it relies on Core Audio process taps), Apple Silicon.

Built and tested on macOS 27.2 with Swift 6.4, MacBook Pro speakers and a JBL
Charge 4.

## Get it

There are two ways. Pick whichever is easier for you.

| | Download the app | Build it yourself |
|---|---|---|
| You need | nothing | Apple's Command Line Tools (not Xcode) |
| Effort | one extra step on first launch | three commands in Terminal |
| First launch | macOS blocks it until you allow it | opens straight away |
| Trust | you run a binary someone else built | you run what you compiled from this source |

### Option 1: download the ready-made app

1. Download `AudioHub.zip` from the
   [latest release](https://github.com/anton-trautman/audio-hub/releases/latest)
   and unzip it. Move `AudioHub.app` to Applications if you like.
2. Double-click it. macOS refuses with a warning that it cannot verify the app:
   it is signed locally, not with a paid Apple developer certificate.
3. Open **System Settings → Privacy & Security**, scroll down to **Security**,
   and click **Open Anyway** next to the message about Audio Hub. The button
   stays there for about an hour after the blocked attempt. Confirm with your
   password.

From then on it opens like any other app. Apple describes these steps in
[Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/mh40616/mac).
Only do this for software you trust — if you would rather not, use option 2.

### Option 2: build it yourself

Xcode is not needed. Apple's Command Line Tools are enough; install them once
(this also gives you `git`):

```sh
xcode-select --install
```

Then:

```sh
git clone https://github.com/anton-trautman/audio-hub.git
cd audio-hub
./build.sh
```

This compiles `Sources/*.swift` into `build/AudioHub.app` and signs it ad hoc
(locally, without a developer certificate).

An app built on your own Mac is not blocked on first launch.

## First run

Start the app: double-click it, or run `open build/AudioHub.app` if you built
it yourself.

macOS asks for two permissions, each once:

| Permission | When | Why |
|---|---|---|
| System audio recording | the first time you tick an output | to capture what the Mac is playing |
| Microphone | the first time you calibrate | to hear the test chirps |

The window does not respond until the system-audio prompt is answered. Since the
app is signed ad hoc, macOS may ask again after you rebuild it.

## Use

1. Connect your speakers and start some music.
2. Tick the outputs that should play. From this moment Audio Hub mutes the
   normal system output and plays the audio itself on every ticked device.
3. Line the devices up — by ear or with the microphone (below).

Untick all outputs or quit the app to hand audio back to macOS. Your selection
and delays are remembered per device.

### Choosing the source

**Source** at the top of the window decides what is sent to the ticked outputs:

- **Whole system** — everything the Mac plays, notification sounds included.
- **An app** — only that app. Everything else keeps playing on the normal
  output, untouched.

The list shows apps that currently have audio open, so start playback first if
yours is missing. The choice is remembered: if the app is not running, Audio
Hub waits and picks it up when it starts playing.

### Setting delays by hand

Bluetooth speakers lag behind wired and built-in ones, typically by 100–300 ms.
So you delay the device that plays *early* — usually the built-in speakers —
until the echo is gone.

- **Slider** — 0 to 1000 ms.
- **Number field** — type a value and press Enter.
- **↑ / ↓** in the field — ±1 ms; with **Shift** — ±10 ms.
- **Tab** — jump to the next device's field.

A metronome or anything with sharp clicks is much easier to align than music.

### Calibrating with the microphone

Tick at least two outputs and press **Calibrate with microphone**. The music is
muted, each output plays three short chirps in turn (about 3 seconds per
output), and the delays are set from when each chirp reached the Mac's
microphone. The slowest device gets 0 ms, the others get the difference.

- Keep the room quiet and the speakers at a normal listening volume.
- If a device was not heard, nothing changes and the window says which one.
- The result is exact for the spot where the Mac is. If you sit elsewhere, each
  metre of difference in distance is about 3 ms — nudge by ear from there.

Within roughly ±20 ms of the measured value you will not hear an echo; instead
the sound seems to come from whichever device reaches you first. Use that as a
"depth" control: a little less delay pulls the sound towards the Mac, a little
more pushes it out into the room.

### Mixer

- **Master** is the Mac's own output volume — the one the volume keys and the
  menu bar control. Audio Hub watches it and moves every other ticked output
  with it, so the keys (and mute) now move all speakers together. The slider in
  the window moves the same value.
- **Volume** (per device) is the level that device actually plays at. Set each
  speaker where it sounds right; from then on the master moves them all in
  proportion. This matters when devices have very different scales — a TV that
  is loud at 7 % next to laptop speakers that need 50 %.
- **EQ** (per device, under the disclosure arrow) has three bands, ±12 dB each:
  a low shelf at 150 Hz, a mid peak at 1 kHz and a high shelf at 5 kHz.
  **Flat** resets them. Boosting can clip loud material — prefer cutting.

Ticking a device sets its hardware volume from the master and its saved balance
straight away, so a speaker that was turned down on its own may get louder at
that moment. If you change a speaker's volume with its own buttons, it keeps
that level until the next time the master moves.

## Limitations

- One source at a time, and it goes to all ticked outputs; apps cannot be sent
  to different speakers.
- With an app as the source, playback drops out for a moment whenever that app
  starts or ends a helper process that plays audio.
- Delay is capped at 1000 ms.
- The latency a Bluetooth speaker reports to macOS can be far off (ours claimed
  about 95 ms relative to the built-in speakers and measured about 200 ms), so
  Audio Hub measures instead of trusting it.
- Not suitable for video: delayed audio lags the picture.

## How it works

- A Core Audio **process tap** captures all system audio, or only the chosen
  app's processes (helpers included), and mutes its normal playback.
- A private **aggregate device** combines the tap with the ticked outputs and
  keeps their clocks together (drift compensation).
- One IO callback writes the captured audio into a ring buffer; each output
  reads it back at its own offset — that offset is the delay. On the way out
  each output's samples pass through its three EQ biquads and its gain.
- The master is not processed in software: ten times a second the app reads the
  default output's volume and mute, and writes the same volume to the other
  ticked outputs.
- Calibration replaces playback with chirps (1–6 kHz, 50 ms), records the
  microphone, cross-correlates the recording with the chirp and takes the median
  arrival time per output.

| File | What is in it |
|---|---|
| `Sources/AudioEngine.swift` | device list, system volume, EQ maths, tap, aggregate device, IO callback |
| `Sources/Calibration.swift` | chirp, arrival-time analysis, microphone recorder |
| `Sources/App.swift` | SwiftUI window and app state |
| `Info.plist` | bundle metadata and permission prompts |
| `AppIcon.png` | app icon, 1024×1024 with transparent corners |
| `build.sh` | compile, build the icon set, bundle, sign |

## Troubleshooting

- **The Signal bar stays empty while music plays** — system audio recording was
  denied. Allow Audio Hub under System Settings → Privacy & Security → Screen &
  System Audio Recording, then restart the app.
- **"Could not hear …" during calibration** — raise that speaker's volume, move
  it closer or reduce room noise, then retry.
- **Debug log** — run with `AUDIO_HUB_LOG=1` to print engine starts, signal
  peaks and calibration details to stderr:

  ```sh
  open build/AudioHub.app --env AUDIO_HUB_LOG=1 --stderr /tmp/audio-hub.log
  ```

  Adding `--env AUDIO_HUB_CALIBRATE=1` runs a calibration three seconds after
  launch.
- **Self-check** — the calibration analysis (on a synthetic recording) and the
  EQ formulas can be tested without touching any audio device; it exits 0 on
  success:

  ```sh
  build/AudioHub.app/Contents/MacOS/AudioHub --selftest
  ```
