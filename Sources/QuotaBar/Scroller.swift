#if os(macOS)
import AppKit
import SwiftUI

/// Colonne de points de pagination (maquette 09) : un point par compte de la liste, de la
/// couleur de son pire rythme quand il est visible (8 pt), gris quand il est hors zone (6 pt).
/// Clic = défilement animé jusqu'au compte ; survol = son nom en infobulle. Remplace la barre
/// de défilement système, masquée.
struct PaginationDots: View {
    static let width: CGFloat = 14
    static let spacing: CGFloat = 9
    static let visibleSize: CGFloat = 8
    static let hiddenSize: CGFloat = 6
    static let hiddenColor = Color.white.opacity(0.25)

    struct Dot: Identifiable {
        let id: UUID
        let name: String
        let color: Color
    }

    let dots: [Dot]
    let visible: Set<UUID>
    let onSelect: (UUID) -> Void

    var body: some View {
        VStack(spacing: Self.spacing) {
            ForEach(dots) { dot in
                let isVisible = visible.contains(dot.id)
                Button {
                    onSelect(dot.id)
                } label: {
                    Circle()
                        .fill(isVisible ? dot.color : Self.hiddenColor)
                        .frame(width: isVisible ? Self.visibleSize : Self.hiddenSize,
                               height: isVisible ? Self.visibleSize : Self.hiddenSize)
                        .frame(width: Self.width, height: Self.visibleSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(dot.name)
                .accessibilityLabel("Aller à \(dot.name)")
            }
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.18), value: visible)
    }

    /// Comptes dont au moins la moitié de la ligne est dans la zone visible.
    static func visibleIDs(frames: [UUID: CGRect], top: CGFloat, height: CGFloat) -> Set<UUID> {
        let bottom = top + height
        var result = Set<UUID>()
        for (id, frame) in frames where frame.height > 0 {
            let overlap = min(frame.maxY, bottom) - max(frame.minY, top)
            if overlap >= min(frame.height, height) / 2 { result.insert(id) }
        }
        return result
    }
}

/// Posé dans le contenu d'un ScrollView SwiftUI : masque la barre système du NSScrollView
/// sous-jacent et signale chaque mouvement avec la zone visible (haut, hauteur) en coordonnées
/// du document, pour couper le survol et mettre à jour les points de pagination.
/// Défilement commandé de la liste (alignement sur une limite de ligne), côté AppKit.
@MainActor
final class ScrollController {
    weak var scrollView: NSScrollView?
    /// Vrai pendant un défilement automatique : ses mouvements ne comptent pas comme manuels.
    private(set) var animating = false

    /// Fait défiler jusqu'à `offset` (haut de la zone, en coordonnées du document).
    func scroll(to offset: CGFloat, duration: TimeInterval) {
        guard let scrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let y = document.isFlipped ? offset : document.frame.height - clip.bounds.height - offset
        guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
        animating = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                scrollView.reflectScrolledClipView(clip)
                self?.animating = false
            }
        }
    }
}

struct ScrollViewHook: NSViewRepresentable {
    var controller: ScrollController?
    /// `moved` : l'origine a bougé (défilement), et pas seulement la taille de la zone.
    let onScroll: (_ top: CGFloat, _ height: CGFloat, _ moved: Bool) -> Void

    func makeNSView(context: Context) -> HookView {
        let view = HookView()
        view.onScroll = onScroll
        view.controller = controller
        return view
    }

    func updateNSView(_ view: HookView, context: Context) {
        view.onScroll = onScroll
        view.controller = controller
        view.configure()
    }

    final class HookView: NSView {
        var onScroll: ((CGFloat, CGFloat, Bool) -> Void)?
        private var lastOriginY: CGFloat?
        var controller: ScrollController?
        private weak var observed: NSClipView?

        /// Diagnostic : `scroll:<y>` (DebugControl) fait défiler la liste en 0,6 s, sans pointeur.
        static let debugScroll = Notification.Name("quotabar.debug.scroll")

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
            NotificationCenter.default.removeObserver(self, name: Self.debugScroll, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(debugScroll(_:)), name: Self.debugScroll, object: nil)
            }
        }

        @objc private func debugScroll(_ note: Notification) {
            guard let y = note.object as? Double, let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.6
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            } completionHandler: {
                MainActor.assumeIsolated { scrollView.reflectScrolledClipView(clip) }
            }
        }

        func configure() {
            guard window != nil, let scrollView = enclosingScrollView else { return }
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            scrollView.drawsBackground = false
            controller?.scrollView = scrollView
            let clip = scrollView.contentView
            guard observed !== clip else { scrolled(); return }
            if let observed {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observed)
            }
            observed = clip
            clip.postsBoundsChangedNotifications = true
            // Observateur par sélecteur : retiré tout seul à la libération de la vue.
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
            // Zone visible réelle dès l'installation et à chaque changement de taille du clip.
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.frameDidChangeNotification, object: clip)
            DispatchQueue.main.async { [weak self] in self?.scrolled() }
        }

        @objc private func scrolled() {
            guard let clip = observed else { return }
            let rect = clip.documentVisibleRect
            let flipped = clip.documentView?.isFlipped ?? true
            let top = flipped ? rect.minY : (clip.documentView?.frame.height ?? 0) - rect.maxY
            let moved = lastOriginY.map { abs($0 - clip.bounds.origin.y) > 0.5 } ?? false
            lastOriginY = clip.bounds.origin.y
            onScroll?(max(0, top), rect.height, moved)
        }
    }
}
#endif
