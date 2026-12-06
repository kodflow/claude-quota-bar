#if os(macOS)
import QuotaCore
import SwiftUI

/// Section « Réglages » repliable, en bas du popover : lancement au démarrage, intervalle de
/// lecture, notification locale. Même surface et mêmes teintes que les cartes.
struct SettingsSection: View {
    @ObservedObject var model: AccountsModel
    @ObservedObject var loginItem: LoginItemController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Réglages").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.muted)

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Lancer au démarrage", isOn: Binding(get: { loginItem.isOn }, set: { loginItem.setEnabled($0) }))
                if let note = loginItem.note {
                    Text(note).font(.system(size: 11)).foregroundStyle(Palette.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if loginItem.needsApproval {
                    Button("Ouvrir Réglages Système") { loginItem.openSystemSettings() }
                        .buttonStyle(GlassButtonStyle(fill: Palette.accent.opacity(0.18)))
                        .font(.system(size: 12, weight: .medium))
                }
                if let error = loginItem.error {
                    Text(error).font(.system(size: 11)).foregroundStyle(Palette.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Text("Rafraîchissement")
                Spacer(minLength: 8)
                Picker("Rafraîchissement", selection: Binding(get: { model.refreshMinutes },
                                                             set: { model.setRefreshMinutes($0) })) {
                    ForEach(RefreshInterval.allowedMinutes, id: \.self) { minutes in
                        Text(RefreshInterval.label(minutes: minutes)).tag(minutes)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Notifier à 80 % et 95 %", isOn: Binding(get: { model.notificationsEnabled },
                                                                set: { model.setNotificationsEnabled($0) }))
                Text("Notification locale, une fois par fenêtre et par reset.")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
                if let error = model.notificationError {
                    Text(error).font(.system(size: 11)).foregroundStyle(Palette.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
        .onAppear { loginItem.refresh() }
    }
}
#endif
