import AppKit
import SwiftUI
import ClaudeMeterCore

/// The Accounts block in the dropdown: the active account pinned on top (the
/// live limit bars above are its view), inactive accounts dimmed with their
/// last-known numbers, tap to switch. See docs/adr/0002 for the mechanics.
struct AccountsSection: View {
    @EnvironmentObject private var state: AppState
    @State private var pendingSwitchUuid: String?
    @State private var pendingRemoveUuid: String?

    var body: some View {
        if !state.roster.accounts.isEmpty {
            Divider()
            Text("Accounts")
                .font(.subheadline.weight(.semibold))
            ForEach(state.roster.accounts) { account in
                if account.id == state.activeAccountUuid {
                    activeRow(account)
                } else {
                    inactiveRow(account)
                }
            }
            if let error = state.switchErrorDescription {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func activeRow(_ account: KnownAccount) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(account.label)
                if let org = account.identity.organizationName {
                    Text(org)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("active")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(.quaternary))
        }
        .font(.callout)
    }

    private func inactiveRow(_ account: KnownAccount) -> some View {
        Button {
            if claudeAppearsRunning() {
                pendingSwitchUuid = account.id
            } else {
                state.requestSwitch?(account.id)
            }
        } label: {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.label)
                    Text(lastKnownCaption(account))
                        .font(.caption)
                }
                Spacer()
                if state.switchInProgress {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .opacity(0.8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.switchInProgress)
        .help("Switch Claude Code to \(account.identity.emailAddress)")
        .contextMenu {
            Button("Remove account…", role: .destructive) {
                pendingRemoveUuid = account.id
            }
        }
        .confirmationDialog(
            "Claude appears to be running — switching accounts while a session is active can sign it out mid-task.",
            isPresented: Binding(
                get: { pendingSwitchUuid == account.id },
                set: { if !$0 { pendingSwitchUuid = nil } }
            )
        ) {
            Button("Switch anyway", role: .destructive) {
                pendingSwitchUuid = nil
                state.requestSwitch?(account.id)
            }
            Button("Cancel", role: .cancel) { pendingSwitchUuid = nil }
        }
        .confirmationDialog(
            "Remove \(account.identity.emailAddress)? Its stored credential snapshot will be deleted from the keychain.",
            isPresented: Binding(
                get: { pendingRemoveUuid == account.id },
                set: { if !$0 { pendingRemoveUuid = nil } }
            )
        ) {
            Button("Remove", role: .destructive) {
                pendingRemoveUuid = nil
                state.requestRemoveAccount?(account.id)
            }
            Button("Cancel", role: .cancel) { pendingRemoveUuid = nil }
        }
    }

    private func lastKnownCaption(_ account: KnownAccount) -> String {
        let age = account.lastSnapshotAt.formatted(.relative(presentation: .named))
        guard !account.lastKnownLimits.isEmpty else { return "as of \(age)" }
        let percents = account.lastKnownLimits
            .map { "\(Self.shortLabel($0.id)) \(Int($0.percent.rounded()))%" }
            .joined(separator: " · ")
        return "\(percents) — as of \(age)"
    }

    /// "session" → S, "weekly_all" → W, "weekly_scoped:Fable" → F(able initial).
    private static func shortLabel(_ limitID: String) -> String {
        if limitID.hasPrefix("session") || limitID.hasPrefix("five_hour") { return "S" }
        if let colon = limitID.firstIndex(of: ":"), limitID.index(after: colon) < limitID.endIndex {
            return String(limitID[limitID.index(after: colon)]).uppercased()
        }
        return "W"
    }

    /// CLI via Core's pgrep-based detector, desktop app via NSRunningApplication.
    private func claudeAppearsRunning() -> Bool {
        if ClaudeProcessDetector().claudeCLILikelyRunning() { return true }
        return !NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.anthropic.claudefordesktop").isEmpty
    }
}
