import Foundation
import Combine
import Darwin

/// Low-latency LAN UDP audio receiver for Windows PCs (WASAPI Loopback -> AirWave Mac).
///
/// Protocol ("AWAV" v1):
/// - Discovery on UDP 59101: Windows sends "AIRWAVE_DISCOVER"; Mac replies with JSON {"name", "port", "version"}.
/// - Audio on UDP 59100: 16-byte header + interleaved stereo PCM payload:
///   [0..3]   "AWAV"
///   [4]      version (1)
///   [5]      format (1 = Int16 LE, 2 = Float32 LE)
///   [6]      channels (2)
///   [7]      flags (0)
///   [8..11]  sampleRate (UInt32 LE, e.g. 48000 or 44100)
///   [12..15] sequence (UInt32 LE)
///   [16..]   interleaved stereo samples
@MainActor
public final class WindowsAudioReceiver: ObservableObject {
    public static let audioPort: UInt16 = 59100
    public static let discoveryPort: UInt16 = 59101

    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var senderAddress: String = ""
    @Published public private(set) var sourceSampleRate: UInt32 = 48000
    @Published public var channelVolume: Double = 1.0 {
        didSet { audioChannel.setChannelVolume(Float(channelVolume), muted: isChannelMuted) }
    }
    @Published public var isChannelMuted: Bool = false {
        didSet { audioChannel.setChannelVolume(Float(channelVolume), muted: isChannelMuted) }
    }

    public nonisolated let audioChannel: AudioChannel
    private let logger: (String) -> Void
    private var advertisedName: String = "MacBook (AirWave)"

    private nonisolated(unsafe) var audioSock: Int32 = -1
    private nonisolated(unsafe) var discoverySock: Int32 = -1
    private nonisolated(unsafe) var running: Bool = false
    private let audioQueue = DispatchQueue(label: "com.airwave.win.audio", qos: .userInteractive)
    private let discoveryQueue = DispatchQueue(label: "com.airwave.win.discovery", qos: .utility)

    private var watchdogTimer: Timer?
    private nonisolated(unsafe) var lastPacketUptime: UInt64 = 0

    public init(audioChannel: AudioChannel, logger: @escaping (String) -> Void) {
        self.audioChannel = audioChannel
        self.logger = logger
        self.audioChannel.ringBuffer.setTargetPrebufferFrames(1102) // ~25 ms @ 44.1 kHz
    }

    deinit {
        running = false
        if audioSock >= 0 { close(audioSock) }
        if discoverySock >= 0 { close(discoverySock) }
    }

    public func start(advertisedName: String) {
        stop()
        self.advertisedName = advertisedName

        let aSock = Self.bindUDPSocket(port: Self.audioPort, enableBroadcast: false)
        guard aSock >= 0 else {
            logger("[WinPC] Failed to bind UDP audio port \(Self.audioPort)")
            return
        }
        let dSock = Self.bindUDPSocket(port: Self.discoveryPort, enableBroadcast: true)
        if dSock < 0 {
            logger("[WinPC] Warning: failed to bind UDP discovery port \(Self.discoveryPort)")
        }

        self.audioSock = aSock
        self.discoverySock = dSock
        self.running = true
        self.isListening = true
        logger("[WinPC] Listening on UDP \(Self.audioPort) (discovery UDP \(Self.discoveryPort))")

        let nameCopy = advertisedName
        audioQueue.async { [weak self] in
            self?.audioReceiveLoop(sock: aSock)
        }
        if dSock >= 0 {
            discoveryQueue.async { [weak self] in
                self?.discoveryLoop(sock: dSock, advertisedName: nameCopy)
            }
        }

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isConnected else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                if now > self.lastPacketUptime && (now - self.lastPacketUptime) > 3_000_000_000 {
                    self.isConnected = false
                    self.senderAddress = ""
                    self.audioChannel.flush()
                    self.logger("[WinPC] Stream timed out (idle > 3s)")
                }
            }
        }
    }

    public func stop() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        running = false
        if audioSock >= 0 {
            close(audioSock)
            audioSock = -1
        }
        if discoverySock >= 0 {
            close(discoverySock)
            discoverySock = -1
        }
        audioChannel.flush()
        isListening = false
        isConnected = false
        senderAddress = ""
    }

    private nonisolated static func bindUDPSocket(port: UInt16, enableBroadcast: Bool) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        if enableBroadcast {
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        }

        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRes != 0 {
            close(fd)
            return -1
        }
        return fd
    }

    private nonisolated func discoveryLoop(sock: Int32, advertisedName: String) {
        var buf = [UInt8](repeating: 0, count: 512)
        while running {
            var srcAddr = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(sock, &buf, buf.count, 0, sa, &srcLen)
                }
            }
            if n <= 0 { continue }
            if let msg = String(bytes: buf[0..<n], encoding: .utf8),
               msg.trimmingCharacters(in: .whitespacesAndNewlines) == "AIRWAVE_DISCOVER" {
                let safeName = advertisedName.replacingOccurrences(of: "\"", with: "")
                let reply = "{\"name\":\"\(safeName)\",\"port\":\(Self.audioPort),\"version\":1}"
                let bytes = Array(reply.utf8)
                _ = withUnsafePointer(to: &srcAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sock, bytes, bytes.count, 0, sa, srcLen)
                    }
                }
            }
        }
    }

    private nonisolated func audioReceiveLoop(sock: Int32) {
        var buf = [UInt8](repeating: 0, count: 8192)
        var floatScratch = [Float](repeating: 0, count: 4096)
        var resampledScratch = [Float](repeating: 0, count: 4096)
        var lastSenderAddrRaw: UInt32 = 0
        var lastRate: UInt32 = 0

        while running {
            var srcAddr = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(sock, &buf, buf.count, 0, sa, &srcLen)
                }
            }
            if n < 20 { continue }

            // Check magic "AWAV" and version 1
            guard buf[0] == 0x41, buf[1] == 0x57, buf[2] == 0x41, buf[3] == 0x56,
                  buf[4] == 1 else {
                continue
            }

            let format = buf[5]
            let channels = Int(buf[6])
            guard channels == 2 else { continue }

            let sampleRate = UInt32(buf[8])
                | (UInt32(buf[9]) << 8)
                | (UInt32(buf[10]) << 16)
                | (UInt32(buf[11]) << 24)
            guard sampleRate >= 8000 && sampleRate <= 192000 else { continue }

            let payloadBytes = n - 16
            let inFrames: Int
            if format == 1 {
                // Int16 LE stereo
                inFrames = payloadBytes / 4
                guard inFrames > 0 else { continue }
                if floatScratch.count < inFrames * 2 {
                    floatScratch = [Float](repeating: 0, count: inFrames * 2)
                }
                for i in 0..<(inFrames * 2) {
                    let lo = UInt16(buf[16 + i * 2])
                    let hi = UInt16(buf[16 + i * 2 + 1])
                    let s16 = Int16(bitPattern: lo | (hi << 8))
                    floatScratch[i] = Float(s16) / 32768.0
                }
            } else if format == 2 {
                // Float32 LE stereo
                inFrames = payloadBytes / 8
                guard inFrames > 0 else { continue }
                if floatScratch.count < inFrames * 2 {
                    floatScratch = [Float](repeating: 0, count: inFrames * 2)
                }
                buf.withUnsafeBytes { raw in
                    let src = raw.baseAddress!.advanced(by: 16).assumingMemoryBound(to: Float.self)
                    for i in 0..<(inFrames * 2) {
                        floatScratch[i] = src[i]
                    }
                }
            } else {
                continue
            }

            // Resample to 44.1 kHz if sender is 48 kHz (standard Windows WASAPI rate) or other rate
            if sampleRate == 44100 {
                floatScratch.withUnsafeBufferPointer { ptr in
                    audioChannel.ringBuffer.write(interleavedSamples: ptr.baseAddress!, frameCount: inFrames)
                }
            } else {
                let ratio = Double(sampleRate) / 44100.0
                let outFrames = max(1, Int((Double(inFrames) / ratio).rounded()))
                if resampledScratch.count < outFrames * 2 {
                    resampledScratch = [Float](repeating: 0, count: outFrames * 2)
                }
                for o in 0..<outFrames {
                    let srcPos = Double(o) * ratio
                    let idx0 = min(Int(srcPos), inFrames - 1)
                    let idx1 = min(idx0 + 1, inFrames - 1)
                    let frac = Float(srcPos - Double(idx0))
                    let l0 = floatScratch[idx0 * 2]
                    let r0 = floatScratch[idx0 * 2 + 1]
                    let l1 = floatScratch[idx1 * 2]
                    let r1 = floatScratch[idx1 * 2 + 1]
                    resampledScratch[o * 2] = l0 + (l1 - l0) * frac
                    resampledScratch[o * 2 + 1] = r0 + (r1 - r0) * frac
                }
                resampledScratch.withUnsafeBufferPointer { ptr in
                    audioChannel.ringBuffer.write(interleavedSamples: ptr.baseAddress!, frameCount: outFrames)
                }
            }

            let nowUptime = DispatchTime.now().uptimeNanoseconds
            let prevUptime = lastPacketUptime
            lastPacketUptime = nowUptime
            if prevUptime > 0 && nowUptime > prevUptime && (nowUptime - prevUptime) > 2_500_000_000 {
                lastSenderAddrRaw = 0
            }

            let senderAddrRaw = srcAddr.sin_addr.s_addr
            if senderAddrRaw != lastSenderAddrRaw || sampleRate != lastRate {
                lastSenderAddrRaw = senderAddrRaw
                lastRate = sampleRate
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = srcAddr.sin_addr
                inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let senderIP = String(cString: ipBuf)
                Task { @MainActor in
                    let wasConnected = self.isConnected
                    self.isConnected = true
                    self.senderAddress = senderIP
                    self.sourceSampleRate = sampleRate
                    if !wasConnected {
                        self.logger("[WinPC] Connected from \(senderIP) (\(sampleRate) Hz stereo)")
                    }
                }
            }
        }
    }
}
