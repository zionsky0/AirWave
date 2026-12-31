# Third-Party Notices

AirWave incorporates and links against the following open-source projects:

1. **UxPlay** (`Sources/CAirPlayCore/`)
   - Upstream: https://github.com/FDH2/UxPlay
   - License: GNU General Public License v3.0 (GPL-3.0) / LGPL-2.1+
   - Includes portions derived from **RPiPlay** (FD-, dsafa22) and **shairplay** (Juho Vähä-Herttua), as well as `llhttp` (MIT) and `playfair`.
   - Modifications made in AirWave:
     - `dns_sd/dns_sd.c`: Removed restricted `kDNSServiceFlagsIncludeAWDL` while retaining `kDNSServiceFlagsIncludeP2P` for unentitled macOS Bonjour advertisement.
     - `raop_rtp.c`: Added `raop_buffer_flush` on RTP `FLUSH` events and stream restarts to prevent sequence stalls on track/video transitions.
     - `airplay_bridge.c` / `include/CAirPlayCore.h`: Added clean C bridge supporting multiple concurrent AirPlay receiver instances.

2. **OpenSSL (`libcrypto`)**
   - Upstream: https://www.openssl.org/
   - License: Apache License 2.0 (OpenSSL 3.x)

3. **libplist**
   - Upstream: https://github.com/libimobiledevice/libplist
   - License: GNU Lesser General Public License v2.1 (LGPL-2.1)
