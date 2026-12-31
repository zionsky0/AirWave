import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var coordinator: AirPlayCoordinator
    @ObservedObject private var audioEngine: AudioEngine
    @State private var selectedTab: PopoverTab = .mixer

    init(coordinator: AirPlayCoordinator) {
        self.coordinator = coordinator
        self._audioEngine = ObservedObject(wrappedValue: coordinator.audioEngine)
    }

    enum PopoverTab: String, CaseIterable {
        case mixer = "Mixer"
        case eq = "EQ"
        case settings = "Settings"
    }

    var body: some View {
        VStack(spacing: 12) {
            // Header
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(coordinator.connectedCount > 0 ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text("AirWave")
                        .font(.headline)
                }
                Spacer()
                Picker("", selection: $selectedTab) {
                    ForEach(PopoverTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }

            Divider()

            switch selectedTab {
            case .mixer:
                mixerTab
            case .eq:
                EqualizerView(settings: coordinator.settings)
            case .settings:
                SettingsView(coordinator: coordinator)
            }

            Divider()

            // Footer
            HStack {
                Text(statusFooter)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Restart") {
                    coordinator.restartReceivers()
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button("Quit") {
                    coordinator.shutdown()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundColor(.red)
            }
        }
        .padding(14)
        .onAppear {
            audioEngine.setMeteringEnabled(true)
        }
        .onDisappear {
            audioEngine.setMeteringEnabled(false)
        }
    }

    private var statusFooter: String {
        let count = coordinator.connectedCount
        if count == 0 {
            return coordinator.settings.multiDeviceEnabled
                ? "Ready for iPhone & iPad (2 channels)"
                : "Ready for AirPlay audio"
        }
        return count == 1 ? "1 device streaming" : "\(count) devices streaming simultaneously"
    }

    private var mixerTab: some View {
        VStack(spacing: 10) {
            // Active AirPlay channels
            let visibleChannels = coordinator.settings.multiDeviceEnabled
                ? coordinator.channels
                : Array(coordinator.channels.prefix(1))

            ForEach(visibleChannels) { ch in
                ChannelCardView(
                    channel: ch,
                    levels: ch.id < audioEngine.channelLevels.count
                        ? audioEngine.channelLevels[ch.id]
                        : (0, 0),
                    isFlowing: ch.id < audioEngine.channelActive.count
                        ? audioEngine.channelActive[ch.id]
                        : false
                )
            }

            if coordinator.settings.windowsReceiverEnabled {
                WindowsChannelCardView(
                    receiver: coordinator.windowsReceiver,
                    levels: AudioEngine.windowsChannelIndex < audioEngine.channelLevels.count
                        ? audioEngine.channelLevels[AudioEngine.windowsChannelIndex]
                        : (0, 0),
                    isFlowing: AudioEngine.windowsChannelIndex < audioEngine.channelActive.count
                        ? audioEngine.channelActive[AudioEngine.windowsChannelIndex]
                        : false
                )
            }

            // Master Output Device & Volume
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Output")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { coordinator.settings.outputDeviceUID },
                        set: { coordinator.settings.outputDeviceUID = $0 }
                    )) {
                        Text("System Default").tag(AudioOutputDevice.systemDefaultUID)
                        ForEach(coordinator.audioEngine.outputDevices) { dev in
                            Text(dev.name).tag(dev.uid)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                }

                HStack(spacing: 8) {
                    Button {
                        coordinator.settings.isMuted.toggle()
                    } label: {
                        Image(systemName: coordinator.settings.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 18)
                    }
                    .buttonStyle(.borderless)

                    Slider(value: Binding(
                        get: { coordinator.settings.masterVolume },
                        set: { coordinator.settings.masterVolume = $0 }
                    ), in: 0...2.0)

                    Text("\(Int(coordinator.settings.masterVolume * 100))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .cornerRadius(8)
        }
    }
}

private struct ChannelCardView: View {
    @ObservedObject var channel: ReceiverChannel
    let levels: (Float, Float)
    let isFlowing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let art = channel.artwork {
                    Image(nsImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 34, height: 34)
                        .cornerRadius(6)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(channel.isConnected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                            .frame(width: 34, height: 34)
                        Image(systemName: channel.isConnected ? "waveform" : "airplayaudio")
                            .foregroundColor(channel.isConnected ? .accentColor : .secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(channel.isConnected ? channel.connectedClientName : channel.advertisedName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if channel.isConnected {
                            Text(channel.activeCodec.displayName)
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.15))
                                .cornerRadius(3)
                        }
                    }

                    if let pin = channel.displayedPIN {
                        Text("Pairing PIN: \(pin)")
                            .font(.caption.bold())
                            .foregroundColor(.orange)
                    } else if channel.isConnected {
                        if !channel.metadata.isEmpty {
                            Text([channel.metadata.title, channel.metadata.artist].filter { !$0.isEmpty }.joined(separator: " — "))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(isFlowing ? "Streaming audio" : "Connected (idle)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        Text(channel.isListening ? "Waiting for device…" : "Stopped")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
            }

            // Live stereo level bar
            StereoLevelBar(left: levels.0, right: levels.1)

            // Per-channel volume slider (useful when mixing iPhone + iPad!)
            HStack(spacing: 6) {
                Button {
                    channel.isChannelMuted.toggle()
                } label: {
                    Image(systemName: channel.isChannelMuted ? "speaker.slash" : "speaker.wave.1")
                        .font(.caption)
                        .frame(width: 14)
                }
                .buttonStyle(.borderless)

                Slider(value: $channel.channelVolume, in: 0...1.5)
                    .controlSize(.small)

                Text("\(Int(channel.channelVolume * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(8)
    }
}

private struct WindowsChannelCardView: View {
    @ObservedObject var receiver: WindowsAudioReceiver
    let levels: (Float, Float)
    let isFlowing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(receiver.isConnected ? Color.blue.opacity(0.18) : Color.secondary.opacity(0.12))
                        .frame(width: 34, height: 34)
                    Image(systemName: receiver.isConnected ? "desktopcomputer" : "pc")
                        .foregroundColor(receiver.isConnected ? .blue : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(receiver.isConnected ? "Windows PC (\(receiver.senderAddress))" : "Windows PC (LAN)")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if receiver.isConnected {
                            Text("\(receiver.sourceSampleRate / 1000) kHz")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.blue.opacity(0.15))
                                .cornerRadius(3)
                        }
                    }

                    Text(receiver.isConnected
                         ? (isFlowing ? "Streaming low-latency LAN audio" : "Connected (silent)")
                         : (receiver.isListening ? "Listening on UDP \(WindowsAudioReceiver.audioPort)…" : "Stopped"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            StereoLevelBar(left: levels.0, right: levels.1)

            HStack(spacing: 6) {
                Button {
                    receiver.isChannelMuted.toggle()
                } label: {
                    Image(systemName: receiver.isChannelMuted ? "speaker.slash" : "speaker.wave.1")
                        .font(.caption)
                        .frame(width: 14)
                }
                .buttonStyle(.borderless)

                Slider(value: $receiver.channelVolume, in: 0...1.5)
                    .controlSize(.small)

                Text("\(Int(receiver.channelVolume * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(8)
    }
}

private struct StereoLevelBar: View {
    let left: Float
    let right: Float

    var body: some View {
        VStack(spacing: 2) {
            meterRow(level: left)
            meterRow(level: right)
        }
    }

    private func meterRow(level: Float) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(level > 0.85 ? Color.red : (level > 0.6 ? Color.orange : Color.green))
                    .frame(width: max(0, geo.size.width * CGFloat(min(max(level, 0), 1))))
            }
        }
        .frame(height: 3)
    }
}
