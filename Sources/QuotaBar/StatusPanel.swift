#if os(macOS)
import AppKit
import Combine
import QuotaCore
import SwiftUI

/// Item de barre de menus et popover maison : un `NSPanel` sans bordure ancré sous l'item.
///
/// `MenuBarExtra(.window)` ne rétrécit pas sa fenêtre quand le contenu SwiftUI rétrécit (retrait
/// d'un compte, fin de survol) : il reste un grand vide sous le contenu. Ici la taille du panneau
/// suit `preferredContentSize` du `NSHostingController` à chaque changement, bord haut fixe.
/// Le verre dépoli est un `NSVisualEffectView` masqué en rectangle arrondi : aucun cadre carré.
@MainActor
final class StatusPanelController: NSObject, NSWindowDelegate {
    static let cornerRadius: CGFloat = 14
    /// Écart entre le bas de la barre de menus et le haut du popover.
    static let gap: CGFloat = 6

    private let model: AccountsModel
    private let statusItem: NSStatusItem
    private let panel: PopoverPanel
    private let hosting: NSHostingController<AnyView>
    private let effect: NSVisualEffectView
    private var sizeObservation: NSKeyValueObservation?
    private var cancellables: Set<AnyCancellable> = []
    private var labelUpdatePending = false
    private var keyMonitor: Any?
    /// Fermé par perte du focus juste avant un clic sur l'item : ce clic ne doit pas le rouvrir.
    private var closedAt: Date = .distantPast

    init(model: AccountsModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        // Contenu calé en haut : pendant une animation de hauteur, le panneau (déjà agrandi, ou
        // pas encore rétréci) ne recentre pas le contenu.
        hosting = NSHostingController(rootView: AnyView(
            MenuContent(model: model).frame(maxHeight: .infinity, alignment: .top)
        ))
        hosting.sizingOptions = [.preferredContentSize]

        effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.maskImage = Self.roundedMask(radius: Self.cornerRadius)

        panel = PopoverPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.delegate = self

        // Verre, teinte #1e1e28 et contour fin portés par AppKit, sur toute la surface du panneau :
        // la zone découverte pendant une animation reste du même verre teinté.
        let container = NSView()
        container.wantsLayer = true
        effect.frame = container.bounds
        effect.autoresizingMask = [.width, .height]
        container.addSubview(effect)
        let tint = NSView(frame: container.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(hex: 0x1E1E28).withAlphaComponent(0.62).cgColor
        tint.layer?.cornerRadius = Self.cornerRadius
        tint.layer?.cornerCurve = .continuous
        tint.layer?.borderWidth = 1
        tint.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        tint.autoresizingMask = [.width, .height]
        container.addSubview(tint)
        let content = hosting.view
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        panel.contentView = container

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
        }
        updateLabel()

        // Le libellé suit le modèle (pourcentages, compte actif, horloge de 30 s).
        model.objectWillChange
            .sink { [weak self] _ in self?.scheduleLabelUpdate() }
            .store(in: &cancellables)

        sizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.resizeToContent() }
        }

        // Échap ferme le popover quand l'app a le clavier (après un dialogue, par exemple).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, event.window === self.panel else { return event }
            self.close()
            return nil
        }

        // Écran changé (résolution, écran débranché) : le plafond suit.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.updateMaxHeight() }
            .store(in: &cancellables)

        // Une fenêtre de l'app qui prend le focus (dialogue, connexion) ferme le popover.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] note in
                guard let self, let window = note.object as? NSWindow, window !== self.panel else { return }
                self.close()
            }
            .store(in: &cancellables)
    }

    var isShown: Bool { panel.isVisible }
    var windowNumber: Int { panel.windowNumber }
    var frame: NSRect { panel.frame }
    /// Cadre de l'item dans la barre de menus, coordonnées écran (origine en bas à gauche).
    var itemFrame: NSRect {
        guard let button = statusItem.button, let window = button.window else { return .zero }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    // MARK: Libellé

    private func scheduleLabelUpdate() {
        guard !labelUpdatePending else { return }
        labelUpdatePending = true
        // objectWillChange précède la modification : on dessine au tour suivant.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.labelUpdatePending = false
            self.updateLabel()
        }
    }

    private func updateLabel() {
        guard let button = statusItem.button else { return }
        let image = MenuBarImage.make(model: model, now: model.clock)
        button.image = image
        button.setAccessibilityLabel(image.accessibilityDescription)
    }

    // MARK: Ouverture

    @objc private func toggle(_ sender: Any?) {
        DebugControl.log("toggle visible=\(panel.isVisible) key=\(panel.isKeyWindow) sinceClose=\(Date().timeIntervalSince(closedAt))")
        if panel.isVisible {
            close()
        } else if Date().timeIntervalSince(closedAt) > 0.3 {
            open()
        }
    }

    /// Plafond : hauteur visible de l'écran qui porte l'item, moins 12 pt.
    /// Marge laissée sous le panneau, en bas de la zone visible de l'écran.
    static let bottomMargin: CGFloat = 12

    /// Plafond : toute la hauteur visible de l'écran de l'item (sous la barre de menus, au-dessus
    /// du Dock), moins l'écart avec l'item et la marge du bas.
    private var maxHeight: CGFloat {
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        return floor((screen?.visibleFrame.height ?? 1200) - Self.gap - Self.bottomMargin)
    }

    private func updateMaxHeight() {
        let value = maxHeight
        if model.maxPanelHeight != value { model.maxPanelHeight = value }
    }

    func open() {
        model.reloadActive()
        model.loginItem.refresh()
        updateMaxHeight()
        resizeToContent(force: true)
        // Panneau non activant : il devient clé (survol, menus) sans activer l'app ni prendre le
        // focus de l'app au premier plan. Le clavier reste donc à celle-ci.
        panel.makeKeyAndOrderFront(nil)
        statusItem.button?.highlight(true)
    }

    func close() {
        guard panel.isVisible else { return }
        closedAt = Date()
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        model.resetHover()
    }

    func windowDidResignKey(_ notification: Notification) {
        DebugControl.log("resignKey")
        close()
    }

    // MARK: Taille et position

    /// Cale le panneau sur la taille idéale du contenu, bord haut collé sous l'item.
    /// Durée pendant laquelle un rétrécissement attend la fin de l'animation SwiftUI.
    static let shrinkDelay: TimeInterval = 0.26
    private var pendingShrink: DispatchWorkItem?

    private func resizeToContent(force: Bool = false) {
        pendingShrink?.cancel()
        pendingShrink = nil
        var size = hosting.preferredContentSize
        if size.width < 1 || size.height < 1 { size = hosting.view.fittingSize }
        guard size.width >= 1, size.height >= 1 else { return }
        // Le contenu se plafonne lui-même (liste défilante) ; la borne ici n'est qu'un filet.
        let size2 = NSSize(width: ceil(size.width), height: min(ceil(size.height), maxHeight))
        let top: CGFloat
        let left: CGFloat
        if panel.isVisible && !force {
            top = panel.frame.maxY
            left = panel.frame.minX
        } else {
            (left, top) = anchor(for: size2)
        }
        let frame = NSRect(x: left, y: top - size2.height, width: size2.width, height: size2.height)
        guard frame != panel.frame else { return }
        // Agrandir tout de suite (le contenu s'anime vers le bas), rétrécir après l'animation.
        if panel.isVisible && !force && frame.height < panel.frame.height {
            let work = DispatchWorkItem { [weak self] in self?.apply(frame) }
            pendingShrink = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.shrinkDelay, execute: work)
        } else {
            apply(frame)
        }
    }

    private func apply(_ frame: NSRect) {
        DebugControl.log("frame \(Int(frame.width))x\(Int(frame.height))")
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    /// Bord gauche aligné sur l'item, ramené dans l'écran ; haut juste sous la barre de menus.
    private func anchor(for size: NSSize) -> (left: CGFloat, top: CGFloat) {
        guard let button = statusItem.button, let window = button.window else {
            let screen = NSScreen.main?.visibleFrame ?? .zero
            return (screen.maxX - size.width - 8, screen.maxY - Self.gap)
        }
        let itemFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? itemFrame
        var left = itemFrame.midX - size.width / 2
        left = min(max(left, screen.minX + 8), screen.maxX - size.width - 8)
        return (left, itemFrame.minY - Self.gap)
    }

    /// Masque étirable : rectangle arrondi, coins fixes.
    static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Panneau sans bordure qui peut devenir clé (survol, menus) sans activer l'app.
final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

}

/// Délégué d'application : remplace la scène `MenuBarExtra`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AccountsModel?
    private var controller: StatusPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        EditMenu.install()
        let model = AccountsModel()
        self.model = model
        let controller = StatusPanelController(model: model)
        self.controller = controller
        DebugControl.install(controller: controller, model: model)
    }
}

/// Pilotage de diagnostic, actif seulement avec `QUOTABAR_DEBUG=1` : notifications distribuées
/// `quotabar.debug` (open, close, hover:<slug>, unhover, scroll:<y>, import:<dir>|<nom>, remove:<n>) pour capturer la vraie fenêtre avec
/// `screencapture -l`. Le numéro de fenêtre est écrit dans `QUOTABAR_DEBUG_FILE`.
@MainActor
enum DebugControl {
    static let name = Notification.Name("quotabar.debug")
    private static var observer: NSObjectProtocol?

    static let enabled = ProcessInfo.processInfo.environment["QUOTABAR_DEBUG"] == "1"

    static func log(_ message: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("[quotabar] \(message)\n".utf8))
    }

    static func install(controller: StatusPanelController, model: AccountsModel) {
        let env = ProcessInfo.processInfo.environment
        guard env["QUOTABAR_DEBUG"] == "1" else { return }
        let file = env["QUOTABAR_DEBUG_FILE"]
        observer = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated {
                switch command {
                case "open":
                    controller.open()
                case "close":
                    controller.close()
                case _ where command.hasPrefix("hover:"):
                    // hover:<slug> : sortie de la ligne ouverte puis entrée sur celle-ci, avec les
                    // mêmes délais que le vrai survol (aucun déplacement du pointeur).
                    let slug = String(command.dropFirst(6))
                    if let current = model.expandedID { model.hoverExit(current, simulated: true) }
                    if let target = model.accounts.first(where: { $0.slug == slug }) {
                        model.hoverEnter(target.id, simulated: true)
                    }
                case _ where command.hasPrefix("scroll:"):
                    if let y = Double(command.dropFirst(7)) {
                        NotificationCenter.default.post(name: ScrollViewHook.HookView.debugScroll, object: y)
                    }
                case "unhover":
                    if let current = model.expandedID { model.hoverExit(current, simulated: true) }
                case _ where command.hasPrefix("import:"):
                    // import:<dossier>|<nom> : même chemin que « Importer un dossier existant… ».
                    let parts = command.dropFirst(7).split(separator: "|", maxSplits: 1).map(String.init)
                    if let dir = parts.first { model.importConfigDir(dir, name: parts.count > 1 ? parts[1] : "") }
                case _ where command.hasPrefix("remove:"):
                    // remove:<n> : même chemin que « Retirer… », sans la confirmation.
                    if let index = Int(command.dropFirst(7)), model.accounts.indices.contains(index) {
                        model.remove(model.accounts[index].id)
                    }
                default:
                    break
                }
                if let file {
                    let f = controller.frame
                    let i = controller.itemFrame
                    let line = "window=\(controller.windowNumber) shown=\(controller.isShown) frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height)) item=\(Int(i.minX)),\(Int(i.minY)),\(Int(i.width)),\(Int(i.height))\n"
                    try? line.write(toFile: file, atomically: true, encoding: .utf8)
                }
            }
        }
    }
}
#endif
