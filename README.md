<img src="AppIcon.svg" width="128" alt="Spatialize app icon">

# Spatialize

Apple's Spatial Audio (Fixed mode) for Spotify, and any other app, on macOS.

macOS only spatializes audio played through Apple's own media frameworks, so apps like Spotify
never get Spatialize Stereo. Spatialize measures what Apple's spatializer does on your Mac and
applies that processing to the apps you choose, in real time.

## Requirements

- macOS 14.2 or later
- AirPods or Beats that support Spatial Audio

## Install

1. Download `Spatialize-vX.Y.Z.zip` from
   [Releases](https://github.com/yousofss/spotify-spatializer/releases/latest) and unzip it.
2. Move `Spatialize.app` to Applications and open it.
3. macOS blocks the first launch because the app isn't notarized. Open System Settings →
   Privacy & Security, click Open Anyway, and allow audio capture when asked.

## First launch: measure your AirPods

Spatialize needs a one-time measurement of about a minute. It captures your Personalized Spatial
Audio profile and the loudness at your current volume, so it has to happen on your Mac with your
AirPods.

1. Put your AirPods on.
2. When the dialog appears, open Control Center → Sound, set Spatialize Stereo to Fixed for
   Spatialize, and click Measure.
3. Wait for the chime. The measurement is silent and takes about 40 seconds.

Measure again from the menu after changing your Personalized Spatial Audio profile, after major
macOS updates, or to match a different listening volume.

## Use

The AirPods icon in the menu bar opens the menu. The switch at the top turns Spatialize on or off,
with what it's doing right now underneath. Below it is the current output; its icon lights up
while its sound is being spatialized. Spatialize follows output device changes and attaches to the
target apps whenever they play. The menu also has:

- **Target Apps**: which apps to spatialize (Spotify by default). Skip apps that already get
  Apple's spatialization, like Apple Music or video in Safari and QuickTime, or they're
  processed twice.
- **Bypass**: plays the original sound without a restart, to compare.
- **High-Quality AirPods Mic** (off by default): lets you use the AirPods mic while the sound stays
  in 48 kHz stereo. Needs AirPods Pro 2 or later, or AirPods 4.
  - It can only start while nothing is playing. Until then the Mac's microphone stays the input.
  - A connected Bluetooth keyboard, mouse or game controller blocks it.
  - While it's on, pressing an AirPods stem mutes the mic instead of pausing playback, and bass is
    slightly lighter.
  - It pauses while the Mac sleeps or sits unused for 10 minutes, to save the AirPods' battery.
- **Use Built-in Mic** (on by default): keeps the Mac's microphone as the input, because using
  the AirPods mic drops them into low-quality call mode. Turn it off to take calls on the AirPods.

Under **Options**:

- **Keep Balance Centered** (off by default): centers the balance each time macOS moves it.
  This also undoes a balance you set in Sound settings.
- **Launch at Login**
- **Reset Audio**: rebuilds the audio pipeline and centers the output balance if playback sounds
  off or leans to one side.
- **Measure Spatial Audio…**: measures the current output. Each pair of headphones keeps its own
  measurement. Outputs that are not measured, like the Mac speakers, play unprocessed.

## How it works

1. Spatialize plays sine sweeps in a short movie through AVPlayer, where macOS applies its real
   spatializer, and records the result with a Core Audio process tap.
2. The sweeps are deconvolved into the four impulse responses of the render (L→L, L→R, R→L,
   R→R). They include the binaural room response, Apple's tuning, and your personal profile.
3. The menu bar app taps the target apps, mutes their direct output, convolves the audio with
   those responses (partitioned FFT, ~21 ms latency), lowers it by 6 dB so loud tracks don't
   clip, and plays the result.

The result closely matches Apple's Fixed mode at the volume you measured at. Impulse responses
can't capture any processing that changes with the level of the music.

High-Quality AirPods Mic asks macOS's Bluetooth driver for Stereo HFP, a call profile it supports
but doesn't pick by itself. [Airband](https://tangled.org/kaeden.codes/airband) by Kaeden Murphy
(MIT) worked out how.

## Build from source

```
./build.sh
```

Produces a universal `build/Spatialize.app`. Pushing a version tag
(`git tag v1.1.0 && git push origin v1.1.0`) makes GitHub Actions build it and publish a release.

- `Sources/`: menu bar app, convolution engine, measurement, and mic mode
- `Tests/`: checks for the IR extraction, convolution, limiter, and mic mode
- `.github/workflows/build.yml`: builds every push, publishes a release for each `v*` tag

---

This project is fully vibecoded. It works great on my machine, but if something breaks on
yours or you see room for improvement, PRs are very welcome.
