#if os(macOS)
import AppKit

/// Menu principal minimal. Une app `LSUIElement` n'en a pas, donc ⌘X/⌘C/⌘V/⌘A/⌘Z ne sont routés
/// vers aucun first responder et les champs de saisie ignorent le collage. Le menu reste invisible
/// (pas de barre de menus pour ce type d'app) mais fait passer les raccourcis.
@MainActor
enum EditMenu {
    static func install() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quitter QuotaBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Édition")
        edit.addItem(withTitle: "Annuler", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Rétablir", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        NSApp.mainMenu = main
    }

    /// Contenu du presse-papiers nettoyé pour un jeton : tout blanc ou retour est retiré. Jamais
    /// journalisé ni affiché ; `nil` si le presse-papiers ne contient pas de texte.
    static func pasteboardToken() -> String? {
        guard let raw = NSPasteboard.general.string(forType: .string) else { return nil }
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        return cleaned.isEmpty ? nil : cleaned
    }
}
#endif
