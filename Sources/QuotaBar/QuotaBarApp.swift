import QuotaCore

#if os(macOS)
import AppKit

/// Point d'entrée AppKit : l'item de barre de menus et son popover sont gérés par
/// `StatusPanelController` (voir StatusPanel.swift) plutôt que par `MenuBarExtra`, dont la
/// fenêtre ne rétrécit pas avec son contenu.
@main
enum QuotaBarApp {
    static func main() {
        // Une écriture dans le tube d'un processus fils déjà fermé (`op`) échoue en EPIPE au lieu
        // de tuer l'app.
        signal(SIGPIPE, SIG_IGN)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}
#else
// Sous Linux seule la bibliothèque a un sens ; l'exécutable existe pour que `swift build` passe.
@main
struct QuotaBarStub {
    static func main() {
        print("QuotaBar n'est disponible que sous macOS (QuotaCore \(QuotaCore.version)).")
    }
}
#endif
