import SwiftUI

struct SettingsView: View {
    @ObservedObject var coordinator: AirPlayCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AirPlay Receiver Name")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("Receiver Name", text: Binding(
                    get: { coordinator.settings.receiverName },
                    set: { coordinator.settings.receiverName = $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }

            Toggle("Multi-Device Mode (2 Simultaneous Channels)", isOn: Binding(
                get: { coordinator.settings.multiDeviceEnabled },
                set: { coordinator.settings.multiDeviceEnabled = $0 }
            ))
            .font(.subheadline)

            Text("Advertises two AirPlay receivers (1 & 2) and mixes iPhone + iPad audio together in real time.")
                .font(.caption2)
                .foregroundColor(.secondary)

            Divider()

            HStack {
                Text("Buffer Latency")
                    .font(.subheadline)
                Spacer()
                Picker("", selection: Binding(
                    get: { coordinator.settings.latencyPreset },
                    set: { coordinator.settings.latencyPreset = $0 }
                )) {
                    ForEach(LatencyPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .labelsHidden()
                .frame(width: 155)
            }

            Toggle("Sync iPhone / iPad Volume", isOn: Binding(
                get: { coordinator.settings.syncPhoneVolume },
                set: { coordinator.settings.syncPhoneVolume = $0 }
            ))
            .font(.subheadline)

            Toggle("Launch at Login", isOn: Binding(
                get: { coordinator.settings.launchAtLogin },
                set: { coordinator.settings.launchAtLogin = $0 }
            ))
            .font(.subheadline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Optional Password (Keychain)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                SecureField("Leave blank for open access", text: Binding(
                    get: { coordinator.settings.password },
                    set: { coordinator.settings.password = $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }
        }
    }
}
