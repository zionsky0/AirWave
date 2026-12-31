import Foundation
import Combine
import ServiceManagement

public enum LatencyPreset: String, CaseIterable, Identifiable, Sendable {
    case low = "low"
    case balanced = "balanced"
    case smooth = "smooth"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .low: return "Low (~60ms)"
        case .balanced: return "Balanced (~125ms)"
        case .smooth: return "Smooth (~250ms)"
        }
    }

    public var targetBufferFrames: Int {
        switch self {
        case .low: return 2646       // ~60 ms @ 44.1 kHz
        case .balanced: return 5512  // ~125 ms @ 44.1 kHz
        case .smooth: return 11025   // ~250 ms @ 44.1 kHz
        }
    }
}

@MainActor
public final class SettingsStore: ObservableObject {
    public static let eqFrequencies: [Float] = [60, 230, 910, 3600, 14000]
    public static let eqLabels: [String] = ["60Hz", "230Hz", "910Hz", "3.6k", "14k"]

    private let defaults = UserDefaults.standard

    @Published public var receiverName: String {
        didSet { defaults.set(receiverName, forKey: "receiverName") }
    }
    @Published public var multiDeviceEnabled: Bool {
        didSet { defaults.set(multiDeviceEnabled, forKey: "multiDeviceEnabled") }
    }
    @Published public var windowsReceiverEnabled: Bool {
        didSet { defaults.set(windowsReceiverEnabled, forKey: "windowsReceiverEnabled") }
    }
    @Published public var outputDeviceUID: String {
        didSet { defaults.set(outputDeviceUID, forKey: "outputDeviceUID") }
    }
    @Published public var masterVolume: Double {
        didSet { defaults.set(masterVolume, forKey: "masterVolume") }
    }
    @Published public var isMuted: Bool {
        didSet { defaults.set(isMuted, forKey: "isMuted") }
    }
    @Published public var syncPhoneVolume: Bool {
        didSet { defaults.set(syncPhoneVolume, forKey: "syncPhoneVolume") }
    }
    @Published public var latencyPreset: LatencyPreset {
        didSet { defaults.set(latencyPreset.rawValue, forKey: "latencyPreset") }
    }
    @Published public var eqEnabled: Bool {
        didSet { defaults.set(eqEnabled, forKey: "eqEnabled") }
    }
    @Published public var eqGains: [Float] {
        didSet { defaults.set(eqGains, forKey: "eqGains") }
    }
    @Published public var password: String {
        didSet { KeychainStore.savePassword(password) }
    }
    @Published public var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: "launchAtLogin")
            updateLoginItem(enabled: launchAtLogin)
        }
    }

    public let baseHardwareAddress: [UInt8]

    public init() {
        let hostName = Host.current().localizedName ?? "MacBook"
        let defaultName = "\(hostName) (AirWave)"
        self.receiverName = defaults.string(forKey: "receiverName") ?? defaultName
        self.multiDeviceEnabled = defaults.object(forKey: "multiDeviceEnabled") as? Bool ?? true
        self.windowsReceiverEnabled = defaults.object(forKey: "windowsReceiverEnabled") as? Bool ?? true
        self.outputDeviceUID = defaults.string(forKey: "outputDeviceUID") ?? AudioOutputDevice.systemDefaultUID
        self.masterVolume = defaults.object(forKey: "masterVolume") as? Double ?? 1.0
        self.isMuted = defaults.bool(forKey: "isMuted")
        self.syncPhoneVolume = defaults.object(forKey: "syncPhoneVolume") as? Bool ?? true
        let presetRaw = defaults.string(forKey: "latencyPreset") ?? LatencyPreset.balanced.rawValue
        self.latencyPreset = LatencyPreset(rawValue: presetRaw) ?? .balanced
        self.eqEnabled = defaults.bool(forKey: "eqEnabled")
        if let savedEQ = defaults.array(forKey: "eqGains") as? [Float], savedEQ.count == 5 {
            self.eqGains = savedEQ
        } else {
            self.eqGains = [0, 0, 0, 0, 0]
        }
        self.password = KeychainStore.loadPassword()
        self.launchAtLogin = defaults.bool(forKey: "launchAtLogin")

        if let savedMac = defaults.array(forKey: "hardwareAddressBytes") as? [Int], savedMac.count == 6 {
            self.baseHardwareAddress = savedMac.map { UInt8($0 & 0xFF) }
        } else {
            var mac: [UInt8] = [0x02, 0xA1, 0x57, 0x00, 0x00, 0x00]
            mac[3] = UInt8(arc4random_uniform(256))
            mac[4] = UInt8(arc4random_uniform(256))
            mac[5] = UInt8(arc4random_uniform(256)) & 0xFC
            defaults.set(mac.map { Int($0) }, forKey: "hardwareAddressBytes")
            self.baseHardwareAddress = mac
        }
    }

    /// Returns a unique 6-byte MAC address for each receiver channel (0, 1, ...).
    public func hardwareAddress(forChannel index: Int) -> [UInt8] {
        var mac = baseHardwareAddress
        mac[5] = mac[5] ^ UInt8(index & 0x03)
        return mac
    }

    /// Returns the Bonjour display name for a given channel.
    public func displayName(forChannel index: Int) -> String {
        let base = receiverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = base.isEmpty ? "MacBook (AirWave)" : base
        if !multiDeviceEnabled {
            return clean
        }
        return "\(clean) \(index + 1)"
    }

    private func updateLoginItem(enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Ignore in unsigned/dev builds where SMAppService may require app bundle installation
            }
        }
    }
}
