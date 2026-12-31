import SwiftUI

struct EqualizerView: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("Enable 5-Band EQ", isOn: $settings.eqEnabled)
                    .toggleStyle(.switch)
                    .font(.subheadline)
                Spacer()
                Button("Flat") {
                    settings.eqGains = [0, 0, 0, 0, 0]
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            VStack(spacing: 8) {
                ForEach(0..<5, id: \.self) { idx in
                    HStack(spacing: 8) {
                        Text(SettingsStore.eqLabels[idx])
                            .font(.caption.monospacedDigit())
                            .frame(width: 40, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(settings.eqGains[idx]) },
                                set: { settings.eqGains[idx] = Float($0) }
                            ),
                            in: -12...12
                        )
                        .disabled(!settings.eqEnabled)
                        Text(String(format: "%+.0f dB", settings.eqGains[idx]))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .cornerRadius(8)
        }
    }
}
