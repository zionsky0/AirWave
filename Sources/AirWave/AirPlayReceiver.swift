import Foundation
import AppKit
import Combine
import os
import CAirPlayCore

/// Represents one independent AirPlay receiver endpoint (e.g. Channel 1 for iPhone, Channel 2 for iPad).
@MainActor
public final class ReceiverChannel: ObservableObject, Identifiable {
    public let id: Int
    @Published public private(set) var advertisedName: String = ""
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var listeningPort: UInt16 = 0
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var connectedClientName: String = ""
    @Published public private(set) var connectedClientModel: String = ""
    @Published public private(set) var activeCodec: AirPlayCodec = .alac
    @Published public private(set) var metadata: TrackMetadata = TrackMetadata()
    @Published public private(set) var artwork: NSImage?
    @Published public private(set) var displayedPIN: String?
    @Published public var channelVolume: Double = 1.0 {
        didSet { audioChannel.setChannelVolume(Float(channelVolume), muted: isChannelMuted) }
    }
    @Published public var isChannelMuted: Bool = false {
        didSet { audioChannel.setChannelVolume(Float(channelVolume), muted: isChannelMuted) }
    }

    public nonisolated let audioChannel: AudioChannel
    private var bridge: OpaquePointer?
    private var retainedSelf: Unmanaged<ReceiverChannel>?
    private let logger: (String) -> Void
    private nonisolated let packetState = OSAllocatedUnfairLock(initialState: (receivedAny: false, lastCodec: UInt8(255)))

    public init(id: Int, audioChannel: AudioChannel, logger: @escaping (String) -> Void) {
        self.id = id
        self.audioChannel = audioChannel
        self.logger = logger
    }

    deinit {
        if let b = bridge {
            airplay_bridge_destroy(b)
        }
    }

    public func start(name: String, hwAddr: [UInt8], password: String) {
        stop()
        advertisedName = name
        packetState.withLock {
            $0.receivedAny = false
            $0.lastCodec = 255
        }

        let box = Unmanaged.passRetained(self)
        self.retainedSelf = box

        var cbs = airplay_bridge_callbacks_t()
        cbs.context = box.toOpaque()

        cbs.on_audio_format = { ctx, ct, spf in
            guard let ctx else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let codec = AirPlayCodec(rawValue: ct) ?? .alac
            ch.audioChannel.configureFormat(codec: codec, samplesPerFrame: spf)
            Task { @MainActor in
                ch.activeCodec = codec
                ch.logger("[Ch \(ch.id + 1)] Stream format: \(codec.displayName) (spf=\(spf))")
            }
        }

        cbs.on_audio_packet = { ctx, dataPtr, len, ct, _, _, _, ntpLocal in
            guard let ctx, let dataPtr, len > 0 else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let packetData = Data(bytes: dataPtr, count: Int(len))
            let codec = AirPlayCodec(rawValue: ct) ?? .alac
            ch.audioChannel.enqueueEncodedPacket(packetData, codec: codec, ntpLocalNs: ntpLocal)
            let (isFirst, codecChanged) = ch.packetState.withLock { state -> (Bool, Bool) in
                let first = !state.receivedAny
                let changed = state.lastCodec != ct
                state.receivedAny = true
                state.lastCodec = ct
                return (first, changed)
            }
            if isFirst || codecChanged {
                let packetLen = len
                Task { @MainActor in
                    if isFirst {
                        ch.logger("[Ch \(ch.id + 1)] First audio packet: \(codec.displayName), \(packetLen) bytes")
                    }
                    if ch.activeCodec != codec {
                        ch.activeCodec = codec
                    }
                }
            }
        }

        cbs.on_audio_flush = { ctx in
            guard let ctx else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            ch.audioChannel.flush()
        }

        cbs.on_audio_volume = { ctx, volumeDB in
            guard let ctx else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            ch.audioChannel.setAirPlayVolumeDB(volumeDB)
        }

        cbs.on_audio_metadata = { ctx, dmapPtr, len in
            guard let ctx, let dmapPtr, len > 0 else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let data = Data(bytes: dmapPtr, count: Int(len))
            let parsed = DMAPParser.parse(data)
            Task { @MainActor in
                if !parsed.isEmpty {
                    ch.metadata = parsed
                }
            }
        }

        cbs.on_audio_coverart = { ctx, imgPtr, len in
            guard let ctx, let imgPtr, len > 0 else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let data = Data(bytes: imgPtr, count: Int(len))
            Task { @MainActor in
                ch.artwork = NSImage(data: data)
            }
        }

        cbs.on_client_connected = { ctx, _, modelPtr, namePtr in
            guard let ctx else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let model = modelPtr.map { String(cString: $0) } ?? ""
            let clientName = namePtr.map { String(cString: $0) } ?? "Apple Device"
            Task { @MainActor in
                ch.isConnected = true
                ch.connectedClientName = clientName
                ch.connectedClientModel = model
                ch.displayedPIN = nil
                ch.packetState.withLock {
                    $0.receivedAny = false
                    $0.lastCodec = 255
                }
                ch.logger("[Ch \(ch.id + 1)] Connected: \(clientName) (\(model))")
            }
        }

        cbs.on_client_disconnected = { ctx in
            guard let ctx else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            ch.audioChannel.flush()
            Task { @MainActor in
                ch.isConnected = false
                ch.connectedClientName = ""
                ch.connectedClientModel = ""
                ch.metadata = TrackMetadata()
                ch.artwork = nil
                ch.displayedPIN = nil
                ch.logger("[Ch \(ch.id + 1)] Client disconnected")
            }
        }

        cbs.on_display_pin = { ctx, pinPtr in
            guard let ctx, let pinPtr else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let pin = String(cString: pinPtr)
            Task { @MainActor in
                ch.displayedPIN = pin
            }
        }

        cbs.on_log = { ctx, level, msgPtr in
            guard let ctx, let msgPtr else { return }
            let ch = Unmanaged<ReceiverChannel>.fromOpaque(ctx).takeUnretainedValue()
            let msg = String(cString: msgPtr)
            if level <= 6 {
                Task { @MainActor in
                    ch.logger("[Ch \(ch.id + 1)] \(msg)")
                }
            }
        }

        var macBytes = hwAddr
        if macBytes.count < 6 {
            macBytes = [0x02, 0xA1, 0x57, 0x10, 0x20, UInt8(0x30 + id)]
        }

        let created: OpaquePointer? = name.withCString { nameCStr in
            password.withCString { passCStr in
                macBytes.withUnsafeBufferPointer { macBuf in
                    airplay_bridge_create(
                        nameCStr,
                        macBuf.baseAddress!,
                        password.isEmpty ? nil : passCStr,
                        true,
                        0,
                        &cbs
                    )
                }
            }
        }

        guard let created else {
            retainedSelf?.release()
            retainedSelf = nil
            logger("[Ch \(id + 1)] Failed to create AirPlay bridge")
            return
        }

        self.bridge = created
        var boundPort: UInt16 = 0
        let rc = airplay_bridge_start(created, &boundPort)
        if rc == 0 {
            listeningPort = boundPort
            isListening = true
            logger("[Ch \(id + 1)] AirWave listening as \"\(name)\" on port \(boundPort) (audioOnly=true)")
        } else {
            logger("[Ch \(id + 1)] Failed to start AirPlay bridge (rc=\(rc))")
            stop()
        }
    }

    public func stop() {
        if let b = bridge {
            airplay_bridge_destroy(b)
            bridge = nil
        }
        if let box = retainedSelf {
            box.release()
            retainedSelf = nil
        }
        audioChannel.flush()
        isListening = false
        listeningPort = 0
        isConnected = false
        connectedClientName = ""
        connectedClientModel = ""
        metadata = TrackMetadata()
        artwork = nil
        displayedPIN = nil
    }
}

/// Top-level coordinator managing the shared AudioEngine, SettingsStore, and 1–2 simultaneous AirPlay channels.
@MainActor
public final class AirPlayCoordinator: ObservableObject {
    public let settings: SettingsStore
    public let audioEngine: AudioEngine
    @Published public private(set) var channels: [ReceiverChannel] = []
    public let windowsReceiver: WindowsAudioReceiver
    @Published public private(set) var recentLogs: [String] = []

    private var cancellables = Set<AnyCancellable>()
    private static let logFileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
        return dir.appendingPathComponent("AirWave.log")
    }()

    public var connectedCount: Int {
        channels.filter(\.isConnected).count + (windowsReceiver.isConnected ? 1 : 0)
    }

    public init() {
        let settings = SettingsStore()
        self.settings = settings
        var logClosure: ((String) -> Void)?
        let engine = AudioEngine(latencyPreset: settings.latencyPreset) { msg in
            Task { @MainActor in
                logClosure?(msg)
            }
        }
        self.audioEngine = engine
        let winRx = WindowsAudioReceiver(audioChannel: engine.channel(AudioEngine.windowsChannelIndex)) { msg in
            Task { @MainActor in
                logClosure?(msg)
            }
        }
        self.windowsReceiver = winRx

        logClosure = { [weak self] msg in
            self?.appendLog(msg)
        }
        self.audioEngine.onDiagnosticLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        for idx in 0..<AudioEngine.airPlayChannelCount {
            let ch = ReceiverChannel(id: idx, audioChannel: engine.channel(idx)) { [weak self] msg in
                self?.appendLog(msg)
            }
            ch.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            channels.append(ch)
        }

        winRx.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        audioEngine.$outputDevices
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        audioEngine.$isAnyAudioFlowing
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        bindSettings()
        applyAudioSettings()
        restartReceivers()
    }

    public func restartReceivers() {
        audioEngine.start()
        let activeCount = settings.multiDeviceEnabled ? AudioEngine.airPlayChannelCount : 1
        for (idx, ch) in channels.enumerated() {
            if idx < activeCount {
                let name = settings.displayName(forChannel: idx)
                let mac = settings.hardwareAddress(forChannel: idx)
                ch.start(name: name, hwAddr: mac, password: settings.password)
            } else {
                ch.stop()
            }
        }
        if settings.windowsReceiverEnabled {
            let base = settings.receiverName.trimmingCharacters(in: .whitespacesAndNewlines)
            windowsReceiver.start(advertisedName: base.isEmpty ? "MacBook (AirWave)" : base)
        } else {
            windowsReceiver.stop()
        }
    }

    public func shutdown() {
        for ch in channels {
            ch.stop()
        }
        windowsReceiver.stop()
        audioEngine.stop()
    }

    private func bindSettings() {
        Publishers.CombineLatest4(
            settings.$masterVolume,
            settings.$isMuted,
            settings.$syncPhoneVolume,
            settings.$latencyPreset
        )
        .sink { [weak self] _ in
            self?.applyAudioSettings()
        }
        .store(in: &cancellables)

        Publishers.CombineLatest(settings.$eqGains, settings.$eqEnabled)
            .sink { [weak self] gains, enabled in
                self?.audioEngine.configureEQBands(gains: gains, enabled: enabled)
            }
            .store(in: &cancellables)

        settings.$outputDeviceUID
            .dropFirst()
            .sink { [weak self] uid in
                self?.audioEngine.selectOutputDevice(uid: uid)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            settings.$receiverName.debounce(for: .milliseconds(500), scheduler: RunLoop.main),
            settings.$multiDeviceEnabled,
            settings.$windowsReceiverEnabled,
            settings.$password.debounce(for: .milliseconds(500), scheduler: RunLoop.main)
        )
        .dropFirst()
        .sink { [weak self] _ in
            self?.restartReceivers()
        }
        .store(in: &cancellables)
    }

    private func applyAudioSettings() {
        audioEngine.updateControlSettings(
            macMultiplier: settings.masterVolume,
            isMuted: settings.isMuted,
            syncWithPhone: settings.syncPhoneVolume,
            latencyPreset: settings.latencyPreset
        )
        audioEngine.configureEQBands(gains: settings.eqGains, enabled: settings.eqEnabled)
        audioEngine.selectOutputDevice(uid: settings.outputDeviceUID)
    }

    public func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        recentLogs.append(line)
        if recentLogs.count > 100 {
            recentLogs.removeFirst(recentLogs.count - 100)
        }
        Self.writeLogLine(line)
    }

    private static func writeLogLine(_ line: String) {
        let fm = FileManager.default
        let url = logFileURL
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 1_048_576 {
            try? fm.removeItem(at: url)
        }

        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }

        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            if let data = (line + "\n").data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        }
    }
}
