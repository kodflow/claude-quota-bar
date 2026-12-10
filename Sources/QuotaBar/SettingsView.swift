#if os(macOS)
import QuotaCore
import SwiftUI

/// Section « Réglages » repliable, en bas du popover : lancement au démarrage, intervalle de
/// lecture, notification locale. Même surface et mêmes teintes que les cartes.
struct SettingsSection: View {
    @ObservedObject var model: AccountsModel
    @ObservedObject var loginItem: LoginItemController
    @State private var tokenAccount: UUID?
    /// Jeton collé : jamais affiché, effacé dès qu'il est rangé.
    @State private var pastedToken = ""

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

            yearTokenField
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
        .onAppear { loginItem.refresh() }
    }

    /// « Coller un jeton d'un an » : filet quand la connexion privée ne donne rien. Le jeton est
    /// rangé dans l'élément de trousseau de l'app (compte = e-mail), jamais affiché. Le compte doit
    /// être choisi explicitement parmi ceux qui existent encore : un compte retiré entre-temps
    /// invalide le choix au lieu de router le jeton ailleurs.
    @ViewBuilder
    private var yearTokenField: some View {
        let accounts = model.accounts.filter { $0.email != nil }
        let selected = tokenAccount.flatMap { id in accounts.first { $0.id == id }?.id }
        if !model.isDemo {
            VStack(alignment: .leading, spacing: 4) {
                Text("Coller un jeton d'un an")
                if accounts.isEmpty {
                    Text("Aucun compte avec un e-mail.").font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else {
                    Picker("Compte", selection: Binding(get: { selected }, set: { tokenAccount = $0 })) {
                        Text("Choisir un compte").tag(UUID?.none)
                        ForEach(accounts) { account in
                            Text(account.label).tag(Optional(account.id))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    HStack(spacing: 6) {
                        SecureField("claude setup-token", text: $pastedToken)
                            .textFieldStyle(.roundedBorder)
                        Button("Ranger") {
                            guard let id = selected else { return }
                            model.storeYearToken(pastedToken, for: id)
                            pastedToken = ""
                        }
                        .disabled(selected == nil || YearToken.sanitize(pastedToken) == nil)
                    }
                    Text("Filet : 5 h et semaine seulement, sans détail par modèle.")
                        .font(.system(size: 11)).foregroundStyle(Palette.muted)
                    Button(selected == nil ? "Importer depuis 1Password (tous les comptes)" : "Importer depuis 1Password") {
                        model.importFromOnePassword(selected.map { [$0] } ?? accounts.map(\.id))
                    }
                    .buttonStyle(GlassButtonStyle(fill: Palette.accent.opacity(0.18)))
                    .font(.system(size: 12, weight: .medium))
                    .disabled(model.onePasswordBusy)
                    .help("Élément API Credential, tag « quotabar », champ email = e-mail du compte, jeton dans credential. "
                          + "1Password peut demander une autorisation.")
                }
                if let message = model.yearTokenMessage {
                    Text(message).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
#endif
