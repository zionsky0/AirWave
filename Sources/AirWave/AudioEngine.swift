import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import Combine
import os

public enum AirPlayCodec: UInt8, Equatable, Sendable {
    case pcm = 1
    case alac = 2
    case aacLC = 4
    case aacELD = 8

    public var displayName: String {
        switch self {
        case .pcm: return "PCM 16-bit"
        case .alac: return "ALAC Lossless"
        case .aacLC: return "AAC-LC"
        case .aacELD: return "AAC-ELD"
        }
    }
}

public enum AirPlayVolumeConverter {
    /// Converts AirPlay dB volume (`-144.0` = mute, `-30.0 ... 0.0` = audible range) to linear gain `[0, 1]`.
    public static func linearGain(fromAirPlayDB db: Float) -> Float {
        if db <= -140.0 { return 0.0 }
        let clamped = max(-30.0, min(0.0, db))
        return pow(10.0, clamped / 20.0)
    }
}

public struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String

    public static let systemDefaultUID = "system-default"
}

public enum AudioDeviceCatalog {
    public static func defaultOutputDeviceID() -> AudioDeviceID? {
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )
        return (status == noErr && devID != 0) ? devID : nil
    }

    public static func listOutputDevices() -> [AudioOutputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs
        ) == noErr else { return [] }

        var results: [AudioOutputDevice] = []
        for id in deviceIDs {
            if !hasOutputChannels(deviceID: id) { continue }
            guard let name = stringProperty(deviceID: id, selector: kAudioObjectPropertyName),
                  let uid = stringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) else {
                continue
            }
            results.append(AudioOutputDevice(id: id, uid: uid, name: name))
        }
        return results
    }

    private static func hasOutputChannels(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let bufList = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, bufList) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }
}

/// Lock-protected preallocated stereo Float32 ring buffer safe for real-time audio callbacks.
public final class AudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    private let channels: Int = 2
    private var storage: UnsafeMutablePointer<Float>
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var countFrames: Int = 0
    private var isBuffering: Bool = true
    private var targetPrebufferFrames: Int
    private var fadeInRemaining: Int = 0
    private var scheduledReleaseTimeNs: UInt64 = 0
    private var consecutiveEmptyReads: Int = 0
    private var lock = os_unfair_lock()

    public static func currentRealtimeNs() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return UInt64(ts.tv_sec) &* 1_000_000_000 &+ UInt64(ts.tv_nsec)
    }

    public init(capacityFrames: Int = 220500, targetPrebufferFrames: Int = 5512) {
        self.capacityFrames = max(capacityFrames, 8192)
        self.targetPrebufferFrames = max(512, min(targetPrebufferFrames, self.capacityFrames / 2))
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: self.capacityFrames * 2)
        self.storage.initialize(repeating: 0, count: self.capacityFrames * 2)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * channels)
        storage.deallocate()
    }

    public func setTargetPrebufferFrames(_ frames: Int) {
        os_unfair_lock_lock(&lock)
        targetPrebufferFrames = max(512, min(frames, capacityFrames / 2))
        os_unfair_lock_unlock(&lock)
    }

    public var availableFrames: Int {
        os_unfair_lock_lock(&lock)
        let count = countFrames
        os_unfair_lock_unlock(&lock)
        return count
    }

    public func flush() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        countFrames = 0
        isBuffering = true
        fadeInRemaining = 0
        scheduledReleaseTimeNs = 0
        consecutiveEmptyReads = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Writes interleaved stereo Float32 frames into the buffer.
    /// Honors AirPlay NTP target playback timestamp (`ntpLocalNs`) when available so audio stays synced with iPhone/iPad video.
    public func write(interleavedSamples: UnsafePointer<Float>,
                      frameCount: Int,
                      ntpLocalNs: UInt64 = 0,
                      outputLatencyNs: UInt64 = 0) {
        guard frameCount > 0 else { return }
        os_unfair_lock_lock(&lock)

        let maxAllowed = min(capacityFrames, max(targetPrebufferFrames * 4, 154350))
        if countFrames + frameCount > maxAllowed {
            let excess = (countFrames + frameCount) - max(targetPrebufferFrames, maxAllowed / 2)
            let drop = min(excess, countFrames)
            readIndex = (readIndex + drop) % capacityFrames
            countFrames -= drop
        }

        let writable = min(frameCount, capacityFrames - countFrames)
        let firstPart = min(writable, capacityFrames - writeIndex)
        if firstPart > 0 {
            storage.advanced(by: writeIndex * channels)
                .update(from: interleavedSamples, count: firstPart * channels)
        }
        let secondPart = writable - firstPart
        if secondPart > 0 {
            storage.update(from: interleavedSamples.advanced(by: firstPart * channels),
                           count: secondPart * channels)
        }
        writeIndex = (writeIndex + writable) % capacityFrames
        countFrames += writable
        consecutiveEmptyReads = 0

        if isBuffering {
            let nowNs = Self.currentRealtimeNs()
            if scheduledReleaseTimeNs == 0 && ntpLocalNs > 0 {
                let targetNs = ntpLocalNs > outputLatencyNs ? (ntpLocalNs - outputLatencyNs) : ntpLocalNs
                let leadNs = Int64(bitPattern: targetNs) &- Int64(bitPattern: nowNs)
                if leadNs > 30_000_000 && leadNs < 2_500_000_000 {
                    scheduledReleaseTimeNs = targetNs
                }
            }

            if scheduledReleaseTimeNs > 0 {
                if (nowNs >= scheduledReleaseTimeNs && countFrames >= 352) || countFrames >= maxAllowed / 2 {
                    isBuffering = false
                    fadeInRemaining = 64
                }
            } else if countFrames >= targetPrebufferFrames {
                isBuffering = false
                fadeInRemaining = 64
            }
        }

        os_unfair_lock_unlock(&lock)
    }

    /// Reads stereo Float32 samples into non-interleaved left/right buffers. Returns true if audio was active.
    @discardableResult
    public func read(left: UnsafeMutablePointer<Float>,
                     right: UnsafeMutablePointer<Float>,
                     frameCount: Int,
                     gain: Float) -> (active: Bool, peakL: Float, peakR: Float) {
        os_unfair_lock_lock(&lock)

        if isBuffering && scheduledReleaseTimeNs > 0 && countFrames >= 352 && Self.currentRealtimeNs() >= scheduledReleaseTimeNs {
            isBuffering = false
            fadeInRemaining = 64
        }

        if isBuffering || countFrames == 0 {
            if !isBuffering && countFrames == 0 {
                consecutiveEmptyReads += 1
                if consecutiveEmptyReads >= 15 {
                    isBuffering = true
                    scheduledReleaseTimeNs = 0
                }
            }
            os_unfair_lock_unlock(&lock)
            for i in 0..<frameCount {
                left[i] = 0
                right[i] = 0
            }
            return (false, 0, 0)
        }

        consecutiveEmptyReads = 0
        let availableToRead = min(frameCount, countFrames)
        var peakL: Float = 0
        var peakR: Float = 0
        var localFade = fadeInRemaining

        for i in 0..<availableToRead {
            let idx = ((readIndex + i) % capacityFrames) * 2
            var l = storage[idx] * gain
            var r = storage[idx + 1] * gain
            if localFade > 0 {
                let ramp = Float(65 - localFade) / 64.0
                l *= ramp
                r *= ramp
                localFade -= 1
            }
            if l > 1.0 { l = tanh(l) } else if l < -1.0 { l = tanh(l) }
            if r > 1.0 { r = tanh(r) } else if r < -1.0 { r = tanh(r) }

            left[i] = l
            right[i] = r

            let absL = abs(l)
            let absR = abs(r)
            if absL > peakL { peakL = absL }
            if absR > peakR { peakR = absR }
        }

        if availableToRead < frameCount {
            for i in availableToRead..<frameCount {
                left[i] = 0
                right[i] = 0
            }
        }

        fadeInRemaining = localFade
        readIndex = (readIndex + availableToRead) % capacityFrames
        countFrames -= availableToRead

        os_unfair_lock_unlock(&lock)
        return (true, peakL, peakR)
    }
}

/// Decodes AirPlay audio packets (PCM, ALAC, AAC-LC, AAC-ELD) into 44.1 kHz Stereo Float32 PCM.
public final class AirPlayAudioDecoder: @unchecked Sendable {
    private var converter: AudioConverterRef?
    private var currentCodec: AirPlayCodec?
    private var currentSPF: UInt16 = 352

    private final class PacketBox {
        let dataPtr: UnsafeMutablePointer<UInt8>
        let length: Int
        var consumed: Bool = false
        var packetDesc: AudioStreamPacketDescription

        init(ptr: UnsafePointer<UInt8>, length: Int) {
            self.dataPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(length, 1))
            self.dataPtr.initialize(from: ptr, count: length)
            self.length = length
            self.packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(length)
            )
        }

        deinit {
            dataPtr.deallocate()
        }
    }

    public init() {}

    deinit {
        if let conv = converter {
            AudioConverterDispose(conv)
        }
    }

    @discardableResult
    public func configure(codec: AirPlayCodec, framesPerPacket: UInt16) -> OSStatus {
        let spf = framesPerPacket > 0 ? framesPerPacket : (codec == .alac ? 352 : (codec == .aacELD ? 480 : 1024))
        if currentCodec == codec && currentSPF == spf && (codec == .pcm || converter != nil) {
            return noErr
        }

        if let conv = converter {
            AudioConverterDispose(conv)
            converter = nil
        }

        currentCodec = codec
        currentSPF = spf

        if codec == .pcm {
            return noErr
        }

        var inDesc = AudioStreamBasicDescription()
        inDesc.mSampleRate = 44100.0
        inDesc.mChannelsPerFrame = 2
        inDesc.mFramesPerPacket = UInt32(spf)

        switch codec {
        case .alac:
            inDesc.mFormatID = kAudioFormatAppleLossless
            inDesc.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
        case .aacLC:
            inDesc.mFormatID = kAudioFormatMPEG4AAC
            inDesc.mFormatFlags = 0
        case .aacELD:
            inDesc.mFormatID = kAudioFormatMPEG4AAC_ELD
            inDesc.mFormatFlags = 0
        case .pcm:
            return noErr
        }

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: 44100.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConverter)
        guard status == noErr, let conv = newConverter else {
            return status
        }

        if codec == .alac {
            var cookie = Self.alacMagicCookie(frameLength: UInt32(spf))
            _ = cookie.withUnsafeBytes { raw in
                AudioConverterSetProperty(
                    conv,
                    kAudioConverterDecompressionMagicCookie,
                    UInt32(raw.count),
                    raw.baseAddress!
                )
            }
        } else if codec == .aacELD {
            var asc: [UInt8] = [0xF8, 0xE8, 0x50, 0x00] // AAC-ELD 44.1 kHz Stereo, 480 frames
            _ = asc.withUnsafeBytes { raw in
                AudioConverterSetProperty(
                    conv,
                    kAudioConverterDecompressionMagicCookie,
                    UInt32(raw.count),
                    raw.baseAddress!
                )
            }
        } else if codec == .aacLC {
            var asc: [UInt8] = [0x12, 0x10] // AAC-LC 44.1 kHz Stereo
            _ = asc.withUnsafeBytes { raw in
                AudioConverterSetProperty(
                    conv,
                    kAudioConverterDecompressionMagicCookie,
                    UInt32(raw.count),
                    raw.baseAddress!
                )
            }
        }

        converter = conv
        return noErr
    }

    public func decode(packet: UnsafePointer<UInt8>,
                       length: Int,
                       codec: AirPlayCodec,
                       outStatus: UnsafeMutablePointer<OSStatus>? = nil) -> [Float]? {
        guard length > 0 else { return nil }

        if codec == .pcm {
            let sampleCount = length / 2
            var floats = [Float](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                let hi = Int16(Int8(bitPattern: packet[i * 2]))
                let lo = Int16(packet[i * 2 + 1])
                let s16 = (hi << 8) | lo
                floats[i] = Float(s16) / 32768.0
            }
            outStatus?.pointee = noErr
            return floats
        }

        if currentCodec != codec || converter == nil {
            let cfgStatus = configure(codec: codec, framesPerPacket: currentSPF)
            if cfgStatus != noErr {
                outStatus?.pointee = cfgStatus
                return nil
            }
        }

        guard let conv = converter else { return nil }

        let targetFrames = max(Int(currentSPF), 352)
        var outputFloats = [Float](repeating: 0, count: targetFrames * 2)
        var ioOutputDataPacketSize = UInt32(targetFrames)

        let box = PacketBox(ptr: packet, length: length)
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()

        let inputProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
            guard let inUserData else {
                ioNumberDataPackets.pointee = 0
                return 1001
            }
            let pktBox = Unmanaged<PacketBox>.fromOpaque(inUserData).takeUnretainedValue()
            if pktBox.consumed {
                ioNumberDataPackets.pointee = 0
                return 1001 // Sentinel: packet already delivered, avoid permanent converter EOF
            }
            pktBox.consumed = true
            ioNumberDataPackets.pointee = 1
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mNumberChannels = 2
            ioData.pointee.mBuffers.mDataByteSize = UInt32(pktBox.length)
            ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(pktBox.dataPtr)
            if let outDesc = outDataPacketDescription {
                outDesc.pointee = withUnsafeMutablePointer(to: &pktBox.packetDesc) { $0 }
            }
            return noErr
        }

        let status: OSStatus = outputFloats.withUnsafeMutableBytes { rawOut in
            var outBufList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(rawOut.count),
                    mData: rawOut.baseAddress
                )
            )
            return AudioConverterFillComplexBuffer(
                conv,
                inputProc,
                boxPtr,
                &ioOutputDataPacketSize,
                &outBufList,
                nil
            )
        }

        outStatus?.pointee = status
        if (status == noErr || status == 1001) && ioOutputDataPacketSize > 0 {
            let validSamples = Int(ioOutputDataPacketSize) * 2
            if validSamples < outputFloats.count {
                outputFloats.removeSubrange(validSamples..<outputFloats.count)
            }
            return outputFloats
        }
        return nil
    }

    private static func alacMagicCookie(frameLength: UInt32) -> [UInt8] {
        // 24-byte ALACSpecificConfig (big-endian) for 44.1 kHz, 16-bit, 2-channel stereo
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[0] = UInt8((frameLength >> 24) & 0xFF)
        bytes[1] = UInt8((frameLength >> 16) & 0xFF)
        bytes[2] = UInt8((frameLength >> 8) & 0xFF)
        bytes[3] = UInt8(frameLength & 0xFF)
        bytes[4] = 0        // compatibleVersion
        bytes[5] = 16       // bitDepth
        bytes[6] = 40       // pb
        bytes[7] = 10       // mb
        bytes[8] = 14       // kb
        bytes[9] = 2        // numChannels
        bytes[10] = 0x00    // maxRun high
        bytes[11] = 0xFF    // maxRun low
        // maxFrameBytes = 0 (bytes 12..15)
        // avgBitRate = 0 (bytes 16..19)
        let sr: UInt32 = 44100
        bytes[20] = UInt8((sr >> 24) & 0xFF)
        bytes[21] = UInt8((sr >> 16) & 0xFF)
        bytes[22] = UInt8((sr >> 8) & 0xFF)
        bytes[23] = UInt8(sr & 0xFF)
        return bytes
    }
}

/// Per-device audio channel (supports mixing multiple simultaneous AirPlay senders, e.g. iPhone + iPad).
public final class AudioChannel: @unchecked Sendable {
    public let index: Int
    public let ringBuffer: AudioRingBuffer
    private let decoder = AirPlayAudioDecoder()
    private let decodeQueue: DispatchQueue

    struct ChannelState: Sendable {
        var airplayGain: Float = 1.0
        var channelGain: Float = 1.0
        var channelMuted: Bool = false
        var peakL: Float = 0.0
        var peakR: Float = 0.0
        var active: Bool = false
    }

    let stateLock = OSAllocatedUnfairLock(initialState: ChannelState())
    private let masterStateProvider: () -> (masterGain: Float, masterMuted: Bool, syncPhoneVolume: Bool, outputLatencyNs: UInt64)
    private let diagnosticLog: ((String) -> Void)?
    private var decodedPacketCount: Int = 0
    private var decodeErrorCount: Int = 0

    init(index: Int,
         targetPrebufferFrames: Int,
         masterStateProvider: @escaping () -> (Float, Bool, Bool, UInt64),
         diagnosticLog: ((String) -> Void)?) {
        self.index = index
        self.ringBuffer = AudioRingBuffer(capacityFrames: 220500, targetPrebufferFrames: targetPrebufferFrames)
        self.decodeQueue = DispatchQueue(label: "com.airwave.decode.ch\(index)", qos: .userInteractive)
        self.masterStateProvider = masterStateProvider
        self.diagnosticLog = diagnosticLog
    }

    public func flush() {
        decodeQueue.async { [weak self] in
            self?.ringBuffer.flush()
        }
    }

    public func configureFormat(codec: AirPlayCodec, samplesPerFrame: UInt16) {
        decodeQueue.async { [weak self] in
            _ = self?.decoder.configure(codec: codec, framesPerPacket: samplesPerFrame)
        }
    }

    public func setAirPlayVolumeDB(_ db: Float) {
        let linear = AirPlayVolumeConverter.linearGain(fromAirPlayDB: db)
        stateLock.withLock { $0.airplayGain = linear }
    }

    public func setChannelVolume(_ gain: Float, muted: Bool) {
        let clamped = max(0.0, min(gain, 2.0))
        stateLock.withLock {
            $0.channelGain = clamped
            $0.channelMuted = muted
        }
    }

    public func enqueueEncodedPacket(_ data: Data, codec: AirPlayCodec, ntpLocalNs: UInt64 = 0) {
        let outputLatencyNs = masterStateProvider().outputLatencyNs
        decodeQueue.async { [weak self] in
            guard let self else { return }
            var status: OSStatus = noErr
            let samples = data.withUnsafeBytes { rawBuf -> [Float]? in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return self.decoder.decode(packet: base, length: rawBuf.count, codec: codec, outStatus: &status)
            }
            if let samples, !samples.isEmpty {
                let frameCount = samples.count / 2
                samples.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        self.ringBuffer.write(
                            interleavedSamples: base,
                            frameCount: frameCount,
                            ntpLocalNs: ntpLocalNs,
                            outputLatencyNs: outputLatencyNs
                        )
                    }
                }
                self.decodedPacketCount += 1
                if self.decodedPacketCount == 1 || self.decodedPacketCount == 20 {
                    let avail = self.ringBuffer.availableFrames
                    let nowNs = AudioRingBuffer.currentRealtimeNs()
                    let leadMs = ntpLocalNs > 0 ? Int64(bitPattern: ntpLocalNs &- nowNs) / 1_000_000 : 0
                    self.diagnosticLog?("[Ch \(self.index + 1)] Decoded pkt #\(self.decodedPacketCount): \(frameCount)f, ringAvail=\(avail), ntpLead=\(leadMs)ms, outLat=\(outputLatencyNs / 1_000_000)ms")
                }
            } else {
                self.decodeErrorCount += 1
                if self.decodeErrorCount <= 5 || self.decodeErrorCount % 100 == 0 {
                    self.diagnosticLog?("[Ch \(self.index + 1)] Decode failed for \(codec.displayName): OSStatus \(status) (len=\(data.count))")
                }
            }
        }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            let master = self.masterStateProvider()
            let ch = self.stateLock.withLock { ($0.airplayGain, $0.channelGain, $0.channelMuted) }

            let effectiveGain: Float
            if master.masterMuted || ch.2 {
                effectiveGain = 0.0
            } else {
                let phoneComponent = master.syncPhoneVolume ? ch.0 : 1.0
                effectiveGain = phoneComponent * ch.1 * master.masterGain
            }

            let result = self.ringBuffer.read(
                left: leftPtr,
                right: rightPtr,
                frameCount: Int(frameCount),
                gain: effectiveGain
            )

            self.stateLock.withLock { state in
                state.peakL = max(state.peakL * 0.7, result.peakL)
                state.peakR = max(state.peakR * 0.7, result.peakR)
                state.active = result.active
            }
            return noErr
        }
    }
}

/// Shared macOS AVAudioEngine that mixes up to 2 simultaneous AirPlay channels through a 5-band EQ
/// and routes them to the selected output device (speakers or Bluetooth headphones) with auto-recovery.
@MainActor
public final class AudioEngine: ObservableObject {
    public static let maxChannels = 3
    public static let airPlayChannelCount = 2
    public static let windowsChannelIndex = 2

    @Published public private(set) var outputDevices: [AudioOutputDevice] = []
    @Published public private(set) var channelLevels: [(Float, Float)] = Array(repeating: (0, 0), count: maxChannels)
    @Published public private(set) var channelActive: [Bool] = Array(repeating: false, count: maxChannels)
    @Published public private(set) var masterLevelLeft: Float = 0
    @Published public private(set) var masterLevelRight: Float = 0
    @Published public private(set) var isAnyAudioFlowing: Bool = false

    private struct MasterState: Sendable {
        var masterGain: Float = 1.0
        var masterMuted: Bool = false
        var syncPhoneVolume: Bool = true
        var outputLatencyNs: UInt64 = 0
    }

    private nonisolated let masterLock = OSAllocatedUnfairLock(initialState: MasterState())
    public nonisolated let channels: [AudioChannel]

    private var engine = AVAudioEngine()
    private var sourceNodes: [AVAudioSourceNode] = []
    private let channelMixer = AVAudioMixerNode()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 5)

    private var currentOutputUID: String = AudioOutputDevice.systemDefaultUID
    private var appliedDeviceID: AudioDeviceID = 0
    private var wantsRunning: Bool = true
    private var hardwareChangeWorkItem: DispatchWorkItem?
    private var configChangeObserver: NSObjectProtocol?
    private var meterTimer: Timer?
    private var hardwareListenerInstalled = false

    public var onDiagnosticLog: ((String) -> Void)?

    public init(latencyPreset: LatencyPreset = .balanced, diagnosticLog: ((String) -> Void)? = nil) {
        self.onDiagnosticLog = diagnosticLog
        let lock = self.masterLock
        var built: [AudioChannel] = []
        for idx in 0..<Self.maxChannels {
            let ch = AudioChannel(
                index: idx,
                targetPrebufferFrames: latencyPreset.targetBufferFrames,
                masterStateProvider: {
                    lock.withLock { ($0.masterGain, $0.masterMuted, $0.syncPhoneVolume, $0.outputLatencyNs) }
                },
                diagnosticLog: diagnosticLog
            )
            built.append(ch)
        }
        self.channels = built

        configureEQBands(gains: [0, 0, 0, 0, 0], enabled: false)
        refreshDevices()
        installHardwareListeners()
        setupAudioGraph()
    }

    deinit {
        meterTimer?.invalidate()
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        engine.stop()
    }

    public nonisolated func channel(_ index: Int) -> AudioChannel {
        channels[max(0, min(index, channels.count - 1))]
    }

    public func start() {
        wantsRunning = true
        if !engine.isRunning {
            do {
                try engine.start()
                updateOutputLatencyCache()
            } catch {
                onDiagnosticLog?("AVAudioEngine start error: \(error.localizedDescription); rebuilding graph")
                setupAudioGraph()
            }
        }
    }

    public func stop() {
        wantsRunning = false
        engine.stop()
        for ch in channels {
            ch.flush()
        }
    }

    public func updateControlSettings(
        macMultiplier: Double,
        isMuted: Bool,
        syncWithPhone: Bool,
        latencyPreset: LatencyPreset
    ) {
        let clampedGain = Float(max(0.0, min(macMultiplier, 2.0)))
        masterLock.withLock { state in
            state.masterGain = clampedGain
            state.masterMuted = isMuted
            state.syncPhoneVolume = syncWithPhone
        }
        for (idx, ch) in channels.enumerated() {
            // Keep Windows PC LAN channel ultra-low-latency (~25 ms) while AirPlay channels use the preset
            let target = (idx == Self.windowsChannelIndex) ? 1102 : latencyPreset.targetBufferFrames
            ch.ringBuffer.setTargetPrebufferFrames(target)
        }
    }

    public func configureEQBands(gains: [Float], enabled: Bool) {
        eqNode.bypass = !enabled
        for i in 0..<min(5, eqNode.bands.count) {
            let band = eqNode.bands[i]
            band.filterType = (i == 0) ? .lowShelf : (i == 4 ? .highShelf : .parametric)
            band.frequency = SettingsStore.eqFrequencies[i]
            band.bandwidth = 1.0
            band.gain = i < gains.count ? gains[i] : 0.0
            band.bypass = !enabled
        }
    }

    public func selectOutputDevice(uid: String) {
        currentOutputUID = uid
        applySelectedOutputDevice(force: true)
    }

    public func refreshDevices() {
        outputDevices = AudioDeviceCatalog.listOutputDevices()
    }

    private func setupAudioGraph() {
        engine.stop()
        engine = AVAudioEngine()
        sourceNodes.removeAll()

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100.0, channels: 2) else {
            onDiagnosticLog?("Failed to create 44.1 kHz stereo AVAudioFormat")
            return
        }

        engine.attach(channelMixer)
        engine.attach(eqNode)

        for ch in channels {
            let node = ch.makeSourceNode(format: format)
            sourceNodes.append(node)
            engine.attach(node)
            engine.connect(node, to: channelMixer, format: format)
        }

        engine.connect(channelMixer, to: eqNode, format: format)
        engine.connect(eqNode, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        appliedDeviceID = 0
        applySelectedOutputDevice(force: true)
    }

    private func updateOutputLatencyCache() {
        let outLatSec = min(max(engine.outputNode.presentationLatency, 0.0), 1.0)
        let latNs = UInt64(outLatSec * 1_000_000_000.0)
        masterLock.withLock { $0.outputLatencyNs = latNs }
    }

    private func resolveTargetDeviceID() -> AudioDeviceID? {
        if currentOutputUID == AudioOutputDevice.systemDefaultUID {
            return AudioDeviceCatalog.defaultOutputDeviceID()
        } else {
            return outputDevices.first(where: { $0.uid == currentOutputUID })?.id
                ?? AudioDeviceCatalog.defaultOutputDeviceID()
        }
    }

    private func applySelectedOutputDevice(force: Bool = false) {
        guard var devID = resolveTargetDeviceID(), devID != 0 else {
            onDiagnosticLog?("applySelectedOutputDevice: no valid target device ID")
            return
        }

        // Do not interrupt active playback if the target device did not change and engine is running
        if !force && devID == appliedDeviceID && engine.isRunning {
            return
        }

        if engine.isRunning {
            engine.stop()
        }

        guard let audioUnit = engine.outputNode.audioUnit else {
            onDiagnosticLog?("applySelectedOutputDevice: outputNode audioUnit nil; scheduling retry")
            scheduleEngineRecovery(delay: 0.3)
            return
        }

        let setStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        let devName = outputDevices.first(where: { $0.id == devID })?.name ?? "ID \(devID)"

        // Reconnect mainMixerNode -> outputNode so sample rate adapts cleanly (e.g. 48 kHz speakers <-> 44.1 kHz Bluetooth)
        engine.disconnectNodeInput(engine.outputNode)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        if wantsRunning {
            do {
                try engine.start()
                appliedDeviceID = devID
                updateOutputLatencyCache()
                let outFmt = engine.outputNode.outputFormat(forBus: 0)
                onDiagnosticLog?("Output device active: \(devName) (status=\(setStatus), \(Int(outFmt.sampleRate)) Hz, \(outFmt.channelCount) ch)")
            } catch {
                onDiagnosticLog?("Start on \(devName) failed (status=\(setStatus)): \(error.localizedDescription); scheduling retry")
                scheduleEngineRecovery(delay: 0.35)
            }
        } else {
            appliedDeviceID = devID
        }
    }

    private func scheduleEngineRecovery(delay: TimeInterval) {
        hardwareChangeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refreshDevices()
                if !self.engine.isRunning && self.wantsRunning {
                    self.setupAudioGraph()
                } else {
                    self.applySelectedOutputDevice()
                }
            }
        }
        hardwareChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func installHardwareListeners() {
        guard !hardwareListenerInstalled else { return }
        hardwareListenerInstalled = true

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleEngineRecovery(delay: 0.15)
            }
        }

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            DispatchQueue.main
        ) { [weak self] _, _ in
            Task { @MainActor in
                self?.scheduleEngineRecovery(delay: 0.15)
            }
        }

        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            DispatchQueue.main
        ) { [weak self] _, _ in
            Task { @MainActor in
                self?.scheduleEngineRecovery(delay: 0.15)
            }
        }
    }

    public func setMeteringEnabled(_ enabled: Bool) {
        if enabled {
            guard meterTimer == nil else { return }
            startMeterTimer()
        } else {
            meterTimer?.invalidate()
            meterTimer = nil
        }
    }

    private func startMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                var levels: [(Float, Float)] = []
                levels.reserveCapacity(self.channels.count)
                var actives: [Bool] = []
                actives.reserveCapacity(self.channels.count)
                var maxL: Float = 0
                var maxR: Float = 0

                for ch in self.channels {
                    let (pL, pR, active) = ch.stateLock.withLock { state -> (Float, Float, Bool) in
                        let snap = (state.peakL, state.peakR, state.active)
                        state.peakL *= 0.72
                        state.peakR *= 0.72
                        if state.peakL < 0.002 { state.peakL = 0 }
                        if state.peakR < 0.002 { state.peakR = 0 }
                        return snap
                    }
                    let cL = min(max(pL, 0), 1)
                    let cR = min(max(pR, 0), 1)
                    levels.append((cL, cR))
                    actives.append(active)
                    maxL = max(maxL, cL)
                    maxR = max(maxR, cR)
                }

                let levelsChanged = levels.count != self.channelLevels.count || zip(levels, self.channelLevels).contains {
                    abs($0.0 - $1.0) > 0.005 || abs($0.1 - $1.1) > 0.005
                }
                if levelsChanged {
                    self.channelLevels = levels
                }
                if actives != self.channelActive {
                    self.channelActive = actives
                }
                if abs(maxL - self.masterLevelLeft) > 0.005 {
                    self.masterLevelLeft = maxL
                }
                if abs(maxR - self.masterLevelRight) > 0.005 {
                    self.masterLevelRight = maxR
                }
                let flowing = actives.contains(true)
                if flowing != self.isAnyAudioFlowing {
                    self.isAnyAudioFlowing = flowing
                }
            }
        }
    }
}
