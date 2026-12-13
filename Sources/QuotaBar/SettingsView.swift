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

            onePasswordSection
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
        .onAppear { loginItem.refresh() }
    }

    /// Section 1Password, seule source des jetons d'un an, lus par `op` (intégration de l'app 1Password,
    /// Touch ID) et gardés en mémoire. Relecture complète sur geste, et « Ajouter ce compte » pour
    /// un e-mail trouvé dans 1Password sans être suivi (jamais d'ajout silencieux).
    @ViewBuilder
    private var onePasswordSection: some View {
        if !model.isDemo {
            VStack(alignment: .leading, spacing: 4) {
                Text("1Password")
                Text("Jetons d'un an lus par op (intégration de l'app 1Password), gardés en mémoire seulement. "
                     + "Élément au tag quotabar ou API Credential : champ email = e-mail du compte, jeton dans credential.")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Recharger depuis 1Password (tous les comptes)") { model.reloadAllFromOnePassword() }
                    .buttonStyle(GlassButtonStyle(fill: Palette.accent.opacity(0.18)))
                    .font(.system(size: 12, weight: .medium))
                    .disabled(model.onePasswordBusy)
                if let failure = model.vault.failure {
                    Text(failure.message).font(.system(size: 11)).foregroundStyle(Palette.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                untrackedList(model.untrackedOnePasswordEmails)
            }
        }
    }

    /// Hauteur d'une ligne « Non suivi » et nombre de lignes affichées avant défilement.
    private static let untrackedRowHeight: CGFloat = 20
    private static let untrackedVisibleRows = 5

    /// E-mails non suivis : à leur hauteur naturelle s'ils sont peu nombreux, sinon dans une zone
    /// bornée qui défile, pour que chaque « Ajouter ce compte » reste atteignable.
    @ViewBuilder
    private func untrackedList(_ emails: [String]) -> some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            ForEach(emails, id: \.self) { email in
                HStack(spacing: 6) {
                    Text("Non suivi : \(email)").font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Ajouter ce compte") { model.addAccount(email: email) }
                        .buttonStyle(.borderless).font(.system(size: 11)).foregroundStyle(Palette.accent)
                }
                .frame(height: Self.untrackedRowHeight)
            }
        }
        if emails.count > Self.untrackedVisibleRows {
            ScrollView(.vertical) { rows }
                .frame(height: Self.untrackedRowHeight * CGFloat(Self.untrackedVisibleRows))
        } else {
            rows
        }
    }
}
#endif
