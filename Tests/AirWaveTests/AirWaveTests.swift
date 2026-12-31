import Testing
import Foundation
import AudioToolbox
@testable import AirWave
import CAirPlayCore

@Suite("AirWaveTests")
struct AirWaveTests {

    @Test func volumeConverterCurve() {
        #expect(AirPlayVolumeConverter.linearGain(fromAirPlayDB: -144.0) == 0.0)
        #expect(AirPlayVolumeConverter.linearGain(fromAirPlayDB: 0.0) == 1.0)
        let mid = AirPlayVolumeConverter.linearGain(fromAirPlayDB: -15.0)
        #expect(mid > 0.1 && mid < 0.25)
    }

    @Test func dmapParserExtractsTrackFields() {
        func chunk(_ tag: String, _ value: String) -> Data {
            let body = Data(value.utf8)
            var d = Data(tag.utf8)
            var len = UInt32(body.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(body)
            return d
        }
        let inner = chunk("minm", "Midnight City") + chunk("asar", "M83") + chunk("asal", "Hurry Up")
        var payload = Data("mlit".utf8)
        var len = UInt32(inner.count).bigEndian
        withUnsafeBytes(of: &len) { payload.append(contentsOf: $0) }
        payload.append(inner)

        let meta = DMAPParser.parse(payload)
        #expect(meta.title == "Midnight City")
        #expect(meta.artist == "M83")
        #expect(meta.album == "Hurry Up")
    }

    @Test func dmapParserRejectsTruncatedData() {
        let bad = Data([0x6D, 0x69, 0x6E, 0x6D, 0x00, 0x00, 0x10, 0x00, 0x41])
        let meta = DMAPParser.parse(bad)
        #expect(meta.isEmpty)
    }

    @Test func ringBufferPrebufferingAndStereoRead() {
        let rb = AudioRingBuffer(capacityFrames: 16384, targetPrebufferFrames: 512)
        let frames = 600
        var interleaved = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            interleaved[i * 2] = 0.5
            interleaved[i * 2 + 1] = -0.25
        }
        interleaved.withUnsafeBufferPointer { ptr in
            rb.write(interleavedSamples: ptr.baseAddress!, frameCount: frames)
        }
        #expect(rb.availableFrames == frames)

        var left = [Float](repeating: 0, count: 256)
        var right = [Float](repeating: 0, count: 256)
        let res = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                rb.read(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 256, gain: 1.0)
            }
        }
        #expect(res.active == true)
        #expect(res.peakL > 0.4)
        #expect(res.peakR > 0.2)
    }

    @Test func audioDecoderPCMDecodesStereoSamples() {
        let decoder = AirPlayAudioDecoder()
        #expect(decoder.configure(codec: .pcm, framesPerPacket: 352) == noErr)
        let bytes: [UInt8] = [0x40, 0x00, 0xC0, 0x00]
        let out = bytes.withUnsafeBufferPointer { ptr in
            decoder.decode(packet: ptr.baseAddress!, length: bytes.count, codec: .pcm)
        }
        #expect(out?.count == 2)
        #expect(abs((out?[0] ?? 0) - 0.5) < 0.01)
        #expect(abs((out?[1] ?? 0) + 0.5) < 0.01)
    }

    @Test func audioDecoderConfiguresAllAirPlayCodecs() {
        let decoder = AirPlayAudioDecoder()
        #expect(decoder.configure(codec: .alac, framesPerPacket: 352) == noErr)
        #expect(decoder.configure(codec: .aacELD, framesPerPacket: 480) == noErr)
        #expect(decoder.configure(codec: .aacLC, framesPerPacket: 1024) == noErr)
    }

    @Test func dualBridgeStartAndStopSimultaneously() {
        let mac1: [UInt8] = [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x01]
        let mac2: [UInt8] = [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x02]
        var cbs = airplay_bridge_callbacks_t()

        let b1 = "AirWave Test 1".withCString { n in
            mac1.withUnsafeBufferPointer { m in
                airplay_bridge_create(n, m.baseAddress!, nil, true, 0, &cbs)
            }
        }
        let b2 = "AirWave Test 2".withCString { n in
            mac2.withUnsafeBufferPointer { m in
                airplay_bridge_create(n, m.baseAddress!, nil, true, 0, &cbs)
            }
        }
        #expect(b1 != nil)
        #expect(b2 != nil)

        var p1: UInt16 = 0
        var p2: UInt16 = 0
        #expect(airplay_bridge_start(b1, &p1) == 0)
        #expect(airplay_bridge_start(b2, &p2) == 0)
        #expect(p1 > 0 && p2 > 0 && p1 != p2)
        #expect(airplay_bridge_is_running(b1) == true)
        #expect(airplay_bridge_is_running(b2) == true)

        airplay_bridge_destroy(b1)
        airplay_bridge_destroy(b2)
    }
}
