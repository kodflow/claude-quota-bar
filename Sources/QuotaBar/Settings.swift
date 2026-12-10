#if os(macOS)
import Foundation
import QuotaCore
import ServiceManagement
import UserNotifications

/// Lancement à l'ouverture de session, branché sur `SMAppService.mainApp`. L'état affiché est
/// toujours relu du service (`status`), jamais un booléen stocké : l'utilisateur peut l'avoir
/// changé dans Réglages Système.
@MainActor
final class LoginItemController: ObservableObject {
    @Published private(set) var status: SMAppService.Status
    @Published private(set) var error: String?
    private let service = SMAppService.mainApp

    init() { status = SMAppService.mainApp.status }

    func refresh() { status = service.status }

    /// Interrupteur allumé : le service est enregistré (même s'il attend l'approbation).
    var isOn: Bool { status == .enabled || status == .requiresApproval }

    /// Phrase d'état à afficher sous l'interrupteur, nil quand tout va bien.
    var note: String? {
        switch status {
        case .requiresApproval: return "macOS demande votre accord pour ce lancement au démarrage."
        case .notFound: return "Service introuvable : lancez QuotaBar depuis QuotaBar.app."
        default: return nil
        }
    }

    var needsApproval: Bool { status == .requiresApproval }

    func setEnabled(_ on: Bool) {
        do {
            if on { try service.register() } else { try service.unregister() }
            error = nil
        } catch {
            self.error = "Lancement au démarrage impossible : \(error.localizedDescription)"
        }
        refresh()
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Notifications locales : aucune connexion, aucun courriel. La permission n'est demandée qu'à
/// l'activation de l'interrupteur.
@MainActor
final class AlertNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// `UNUserNotificationCenter.current()` plante hors d'un bundle (`swift run`) : on s'en garde.
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func install() {
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Demande l'autorisation ; faux si l'utilisateur refuse ou si elle a déjà été refusée.
    func requestPermission() async -> Bool {
        guard Self.isAvailable else { return false }
        install()
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func deliver(_ alert: UsageAlert, now: Date) {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body(now: now)
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    /// App d'arrière-plan : sans ceci, la bannière n'apparaît pas quand l'app est « active ».
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

/// Clés `UserDefaults` des réglages.
enum SettingsKey {
    static let refreshMinutes = "refreshMinutes"
    static let notifyEnabled = "notifyEnabled"
    static let notifiedKeys = "notifiedKeys"
    /// E-mails (normalisés) dont le jeton d'un an vient de 1Password. Aucun secret.
    static let onePasswordEmails = "onePasswordEmails"
    /// E-mails (normalisés) cherchés dans 1Password sans succès : pas de nouvelle demande au lancement.
    static let onePasswordMissing = "onePasswordMissing"
}
#endif
