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
    /// Jeton de compte de service collé : jamais affiché, effacé dès l'envoi.
    @State private var pastedServiceToken = ""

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

            serviceAccountField
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
        .onAppear { loginItem.refresh() }
    }

    /// « Jeton de compte de service 1Password » : collé, TESTÉ avant d'être rangé (rotation). Jamais
    /// affiché ; compte-rendu sans secret, avec « Ajouter ce compte » pour un e-mail non suivi.
    @ViewBuilder
    private var serviceAccountField: some View {
        if !model.isDemo {
            VStack(alignment: .leading, spacing: 4) {
                Text("Jeton de compte de service 1Password")
                Text(model.hasServiceAccount ? "Compte de service configuré : import 1Password actif."
                                             : "Aucun jeton de compte de service : import 1Password désactivé.")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
                HStack(spacing: 6) {
                    SecureField("ops_…", text: $pastedServiceToken)
                        .textFieldStyle(.roundedBorder)
                    Button("Coller") {
                        if let value = EditMenu.pasteboardToken() { pastedServiceToken = value }
                    }
                    Button("Tester et ranger") {
                        model.installServiceAccount(pastedServiceToken)
                        pastedServiceToken = ""
                    }
                    .disabled(model.onePasswordBusy || ServiceAccountToken(pastedServiceToken) == nil)
                }
                if let message = model.serviceAccountMessage {
                    Text(message).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let report = model.serviceAccountReport {
                    serviceAccountReportView(report)
                }
                if let message = model.onePasswordMessage {
                    Text(message).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func serviceAccountReportView(_ report: ServiceAccountReport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Coffres visibles : \(report.vaults.isEmpty ? "aucun" : report.vaults.joined(separator: ", "))")
            Text("Jetons d'un an trouvés : \(report.tokenCount)")
            if !report.matched.isEmpty {
                Text("Comptes associés : \(report.matched.joined(separator: ", "))")
            }
            if !report.withoutToken.isEmpty {
                Text("Comptes sans jeton : \(report.withoutToken.joined(separator: ", "))")
            }
            ForEach(report.untracked, id: \.self) { email in
                HStack(spacing: 6) {
                    Text("Non suivi : \(email)").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Ajouter ce compte") { model.addDiscoveredAccount(email) }
                        .buttonStyle(.borderless).foregroundStyle(Palette.accent)
                }
            }
        }
        .font(.system(size: 11))
        .fixedSize(horizontal: false, vertical: true)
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
                        Button("Coller") {
                            if let value = EditMenu.pasteboardToken() { pastedToken = value }
                        }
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
                    .disabled(model.onePasswordBusy || !model.hasServiceAccount)
                    .help("Élément API Credential, tag « quotabar », champ email = e-mail du compte, jeton dans credential.")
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
