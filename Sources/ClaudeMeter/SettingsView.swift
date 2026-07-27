import SwiftUI
import ClaudeMeterCore

struct SettingsView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Icon follows", selection: $state.settings.drivingMetricID) {
                Text("Worst of all limits").tag(AppSettings.worstMetricID)
                ForEach(state.snapshot?.limits ?? []) { limit in
                    Text(limit.displayName).tag(limit.id)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Warn (orange) at \(Int(state.settings.warnThreshold))%")
                    .font(.caption)
                Slider(value: $state.settings.warnThreshold, in: 50...100, step: 1)
                    .onChange(of: state.settings.warnThreshold) { _, newValue in
                        if state.settings.criticalThreshold < newValue {
                            state.settings.criticalThreshold = newValue
                        }
                    }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Critical (red) at \(Int(state.settings.criticalThreshold))%")
                    .font(.caption)
                Slider(value: $state.settings.criticalThreshold, in: 50...100, step: 1)
                    .onChange(of: state.settings.criticalThreshold) { _, newValue in
                        if state.settings.warnThreshold > newValue {
                            state.settings.warnThreshold = newValue
                        }
                    }
            }

            Toggle("Launch at login", isOn: $state.settings.launchAtLogin)
                .onChange(of: state.settings.launchAtLogin) { _, enabled in
                    LaunchAtLogin.apply(enabled)
                }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Preview icon states")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    previewButton("Mono", .normal)
                    previewButton("Orange", .warn)
                    previewButton("Red", .critical)
                    previewButton("Gray", .disconnected)
                }
                if state.debugForcedState != nil {
                    Text("Preview active — tap again to release.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func previewButton(_ label: String, _ iconState: IconState) -> some View {
        Button(label) {
            state.debugForcedState = (state.debugForcedState == iconState) ? nil : iconState
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .tint(state.debugForcedState == iconState ? .accentColor : nil)
    }
}
