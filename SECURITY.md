# Security Policy

## Privacy & Security Architecture

- **100% Local Network**: AirWave only listens on your local network for AirPlay streams and never makes outbound internet requests.
- **Credential Storage**: Optional AirPlay passwords are stored in the macOS Keychain (`com.zionsky.airwave`), never in `UserDefaults` or plaintext config files.
- **Log Hygiene**: Local diagnostic logs (`~/Library/Logs/AirWave.log`) are created with `0600` owner-only permissions and automatically rotated at 1 MB.

## Reporting a Vulnerability

If you discover a security issue (for example, in the AirPlay RTSP/HTTP parser, DMAP metadata parser, or audio decoder), please open a private GitHub Security Advisory on this repository rather than posting exploit details in a public issue.
