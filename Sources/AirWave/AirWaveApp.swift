import SwiftUI
import AppKit

@main
struct AirWaveApp: App {
    @StateObject private var coordinator = AirPlayCoordinator()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(coordinator: coordinator)
                .frame(width: 340)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: menuBarSymbolName)
                    .symbolRenderingMode(.hierarchical)
                if coordinator.connectedCount > 1 {
                    Text("\(coordinator.connectedCount)")
                        .font(.system(size: 10, weight: .bold))
                }
            }
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbolName: String {
        if coordinator.settings.isMuted {
            return "airplayaudio.badge.exclamationmark"
        }
        if coordinator.audioEngine.isAnyAudioFlowing {
            return "airplayaudio"
        }
        if coordinator.connectedCount > 0 {
            return "airplayaudio"
        }
        return "hifispeaker"
    }
}
