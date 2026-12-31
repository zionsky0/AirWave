# AirWave

A free, lightweight, native macOS menu bar AirPlay audio receiver built with SwiftUI, CoreAudio, and `AVAudioEngine` — stream audio wirelessly from your **iPhone and iPad to your Mac at the same time** with zero subscriptions.

## Features

- **Native macOS Menu Bar App**: Runs quietly in your menu bar (`LSUIElement`) with zero Dock clutter.
- **Simultaneous Multi-Device Mixing**: Advertises two independent AirPlay receiver channels (`AirWave 1` & `AirWave 2`) **plus a Windows PC LAN receiver** and mixes all three streams together in real time through `AVAudioEngine` — hear your iPhone, iPad, and Windows PC simultaneously with per-channel volume sliders, mute buttons, and live stereo level meters.
- **Windows PC → Mac Low-Latency Streaming (AudioRelay alternative)**: Includes a native Windows WASAPI Loopback sender (`windows/AirWaveSender` C# tray app + `windows/airwave_sender.py` quick-run script) that auto-discovers your Mac over LAN UDP (`59100`/`59101`) and automatically follows both Windows and macOS audio device switches without ever restarting.
- **Lossless & Low-Latency Audio**: Supports **ALAC Lossless**, **AAC-ELD**, **AAC-LC**, and **16-bit PCM** via hardware-accelerated CoreAudio (`AudioConverter`).
- **A/V Sync for Video**: Uses AirPlay NTP playback timestamps and output presentation latency compensation so iPhone/iPad video stays synced with Mac audio.
- **Bluetooth & Headphone Auto-Recovery**: Automatically adapts when switching between MacBook speakers, AirPods, and Bluetooth headphones (48 kHz ↔ 44.1 kHz) without dropping the audio engine.
- **5-Band Equalizer & Volume Boost**: Real-time `AVAudioUnitEQ` with up to 200% soft-clipped master boost and optional iPhone/iPad hardware volume sync.
- **Private & 100% Local**: Zero analytics, zero cloud connections, and optional AirPlay password stored securely in the macOS Keychain.

## Requirements

- macOS 14.0 (Sonoma) or later (Apple Silicon or Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- Homebrew dependencies:
  ```bash
  brew install openssl@3 libplist
  ```

## Build & Install

```bash
git clone https://github.com/zionsky0/AirWave.git
cd AirWave
./build_app.sh --install
open /Applications/AirWave.app
```

Or build locally without installing to `/Applications`:

```bash
./build_app.sh
open build/AirWave.app
```

## Usage

1. Launch **AirWave** — click the speaker icon in your macOS menu bar.
2. When prompted on first launch, click **Allow** for **Local Network** access (required by macOS for Bonjour AirPlay discovery).
3. On your **iPhone**, open **Control Center → AirPlay** and select `<Your Mac> (AirWave) 1`.
4. *(Optional)* On your **iPad**, open **Control Center → AirPlay** and select `<Your Mac> (AirWave) 2` to listen to both devices mixed together at once.
5. Switch output devices (speakers, AirPods, Bluetooth headphones), adjust per-channel volume, or tweak the 5-band EQ directly from the menu bar popover.

## Architecture

- **`Sources/CAirPlayCore/`**: Embedded `UxPlay` RAOP/AirPlay 2 C core with a thread-safe C bridge (`airplay_bridge.c`) supporting multiple simultaneous receiver instances and macOS P2P Bonjour registration.
- **`Sources/AirWave/AudioEngine.swift`**: Lock-free-friendly `AudioRingBuffer` with NTP timestamp gating, CoreAudio `AirPlayAudioDecoder`, per-device `AudioChannel` strips, and a shared `AVAudioEngine` mixer + 5-band EQ with automatic CoreAudio device-switch recovery.
- **`Sources/AirWave/AirPlayReceiver.swift`**: Manages 1–2 `ReceiverChannel` bridges, DMAP track metadata/artwork parsing, and rotating local diagnostics (`~/Library/Logs/AirWave.log`, `0600` permissions, 1 MB cap).
- **`Sources/AirWave/Views/`**: Native SwiftUI menu bar popover, stereo level meters, EQ, and settings.

## Troubleshooting

- **Receiver doesn't appear on iPhone/iPad**: Make sure both devices are on the same Wi-Fi network and **AirWave** is enabled in **System Settings → Privacy & Security → Local Network**.
- **Bluetooth headphones connected but no sound (e.g. Sony WH-1000XM3)**: Older non-multipoint Bluetooth headphones only allow one active A2DP audio device at a time. Disconnect the headphones from your iPhone/iPad Bluetooth settings so your Mac holds the A2DP audio channel, then stream from your phone to your Mac over AirPlay.

## License & Credits

AirWave is licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Built on top of the open-source AirPlay receiver library from [UxPlay](https://github.com/FDH2/UxPlay).
