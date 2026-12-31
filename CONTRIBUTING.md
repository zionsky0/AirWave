# Contributing to AirWave

Contributions, bug reports, and feature ideas are welcome!

## Development Setup

1. Install dependencies:
   ```bash
   brew install openssl@3 libplist
   ```
2. Build and launch:
   ```bash
   ./build_app.sh
   open build/AirWave.app
   ```
3. Inspect runtime logs when debugging AirPlay or CoreAudio behavior:
   ```bash
   tail -f ~/Library/Logs/AirWave.log
   ```

## Guidelines

- Keep `Sources/CAirPlayCore/` changes minimal and well-documented in `THIRD_PARTY_NOTICES.md` so upstream `UxPlay` updates stay easy to merge.
- Do not add network telemetry, analytics, or external cloud dependencies — AirWave is strictly local-only.
- Keep `AVAudioSourceNode` render callbacks allocation-free and lock-minimal.
- By submitting a pull request, you agree to license your contribution under the project's GPL-3.0 license.
