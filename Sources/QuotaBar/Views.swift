#if os(macOS)
import AppKit
import QuotaCore
import SwiftUI

// MARK: - Palette (Ghostty)

enum Palette {
    static let background = Color(hex: 0x1E1E28)
    static let text = Color(hex: 0xF8F8F2)
    static let muted = Color(hex: 0xF8F8F2).opacity(0.65)
    static let accent = Color(hex: 0xBD93F9)
    static let accentText = Color(hex: 0xD6ACFF)
    static let green = Color(hex: 0x50FA7B)
    static let yellow = Color(hex: 0xF1FA8C)
    static let orange = Color(hex: 0xFFB86C)
    static let red = Color(hex: 0xFF5555)
    static let surface = Color.white.opacity(0.06)
    static let stroke = Color.white.opacity(0.10)

    static func tone(_ tone: PaceTone) -> Color {
        switch tone {
        case .green: return green
        case .yellow: return yellow
        case .orange: return orange
        case .red: return red
        }
    }

    static func nsTone(_ tone: PaceTone) -> NSColor {
        switch tone {
        case .green: return NSColor(hex: 0x50FA7B)
        case .yellow: return NSColor(hex: 0xF1FA8C)
        case .orange: return NSColor(hex: 0xFFB86C)
        case .red: return NSColor(hex: 0xFF5555)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

private struct SnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Rendu hors écran (ImageRenderer) : pas de NSVisualEffectView, un fond équivalent à la place.
    var isSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

// MARK: - Verre dépoli

/// En direct, verre, teinte et contour sont portés par le panneau (StatusPanel.swift). En capture
/// hors écran (ImageRenderer), un fond opaque équivalent les remplace.
struct GlassBackground: View {
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        if isSnapshot {
            Palette.background.opacity(0.82)
        }
    }
}

// MARK: - Barre de menus

/// Une puce par fenêtre renvoyée pour le compte actif (session s'il en a une, semaine, semaines
/// par modèle), chacune de la
/// couleur de la barre correspondante du popover (`MenuBarSelection.tones`), grise sans données. Pas de texte. L'image n'est
/// pas un gabarit, sinon la barre de menus la rendrait monochrome.
@MainActor
enum MenuBarImage {
    static let diameter: CGFloat = 8
    static let gap: CGFloat = 4

    static func make(model: AccountsModel, now: Date) -> NSImage {
        let account = model.menuBarAccount
        let snapshot = account.flatMap { model.snapshot(for: $0.id) }
        let tones = MenuBarSelection.tones(snapshot, now: now)
        let colors = tones.map { $0.map(Palette.nsTone) ?? NSColor.systemGray.withAlphaComponent(0.7) }
        let width = CGFloat(colors.count) * diameter + CGFloat(max(0, colors.count - 1)) * gap
        let image = NSImage(size: NSSize(width: ceil(width), height: 16), flipped: false) { rect in
            let y = (rect.height - diameter) / 2
            for (index, color) in colors.enumerated() {
                let x = CGFloat(index) * (diameter + gap)
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: diameter, height: diameter)).fill()
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = description(account: account, snapshot: snapshot)
        return image
    }

    /// « Pro 200 : session 72 %, semaine 61 % » pour VoiceOver et l'infobulle.
    static func description(account: AccountConfig?, snapshot: UsageSnapshot?) -> String {
        guard let account else { return "Quotas Claude : aucun compte" }
        guard let snapshot, !snapshot.isEmpty else { return "\(account.label) : pas de données" }
        let parts = snapshot.windows.map { window -> String in
            let label = window.kind == .session ? "session" : window.kind == .weekly ? "semaine" : "semaine \(window.label)"
            return "\(label) \(Int(window.percent.rounded())) %"
        }
        return "\(account.label) : " + parts.joined(separator: ", ")
    }
}

// MARK: - Popover

/// Design D : le compte actif en grand, les autres en lignes réduites sur toute la largeur.
/// Une ligne survolée s'ouvre sur place en carte détaillée, une seule à la fois.
struct MenuContent: View {
    @ObservedObject var model: AccountsModel

    static let spring = Animation.spring(response: 0.25, dampingFraction: 0.86)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(now: context.date)
        }
        .frame(width: 380)
        .background(GlassBackground())
        .foregroundStyle(Palette.text)
        .environment(\.colorScheme, .dark)
        .onHover { inside in model.pointerInPopover(inside) }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let rows = model.rows(now: now)
        let active = model.activeAccount
        VStack(alignment: .leading, spacing: Self.spacing) {
            Group {
                if let active {
                    AccountCard(model: model, account: active, now: now)
                } else if model.accounts.isEmpty {
                    emptyState
                } else {
                    unknownActive
                }
            }
            .measureHeight(TopHeightKey.self)

            if !rows.isEmpty {
                RowsScroller(model: model, rows: rows, active: active, now: now,
                             maxHeight: rowsMaxHeight(hasRows: true))
            }

            VStack(alignment: .leading, spacing: Self.spacing) {
                if let issue = model.activeSlotIssue {
                    SlotIssueView(model: model, issue: issue)
                }
                if let error = model.switchError ?? model.lastStoreError {
                    Text(error).font(.system(size: 11)).foregroundStyle(Palette.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.settingsOpen {
                    SettingsSection(model: model, loginItem: model.loginItem)
                }
                footer
            }
            .measureHeight(BottomHeightKey.self)
        }
        .padding(Self.padding)
        .onPreferenceChange(TopHeightKey.self) { topHeight = $0 }
        .onPreferenceChange(BottomHeightKey.self) { bottomHeight = $0 }
    }

    static let spacing: CGFloat = 12
    static let padding: CGFloat = 14
    @State private var topHeight: CGFloat = 0
    @State private var bottomHeight: CGFloat = 0

    /// Place laissée à la liste des autres comptes sous le plafond du panneau (hauteur visible
    /// de l'écran) : carte active et pied restent entiers, seule la liste défile.
    private func rowsMaxHeight(hasRows: Bool) -> CGFloat {
        let fixed = Self.padding * 2 + topHeight + bottomHeight + Self.spacing * 2
        // Réglages ouverts, la liste cède de la place pour que le pied reste dans le panneau.
        return max(model.settingsOpen ? 48 : 80, model.maxPanelHeight - fixed)
    }

    // MARK: États

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Aucun compte suivi").font(.system(size: 15, weight: .semibold))
            Text("Ajoutez un compte par son e-mail : QuotaBar ouvre sa propre connexion Claude, séparée de vos sessions.")
                .font(.system(size: 12)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
    }

    private var unknownActive: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Compte actif non suivi").font(.system(size: 14, weight: .semibold))
            Text("~/.claude-usage/active désigne « \(model.activeSlug ?? "?") », absent de la liste.")
                .font(.system(size: 11)).foregroundStyle(Palette.muted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                model.presentAddAccount()
            } label: {
                Text("Ajouter un compte").font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity)
            }
            .buttonStyle(GlassButtonStyle(fill: Palette.accent.opacity(0.18)))

            IconButton(systemName: "arrow.clockwise", help: "Relit tous les comptes (un compte en backoff 429 attend la fin du délai)") { _ in
                model.restartAll()
            }

            IconButton(systemName: "gearshape", help: "Réglages") { anchor in
                settingsMenu().popUp(below: anchor)
            }
        }
    }

    private func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(model.settingsOpen ? "Masquer les réglages" : "Réglages…") { [model] in
            model.settingsOpen.toggle()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Importer un dossier existant…") { [model] in model.presentImport() })
        if !model.detected.isEmpty {
            let item = NSMenuItem(title: "Dossiers détectés", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for dir in model.detected {
                sub.addItem(ClosureMenuItem(dir.replacingOccurrences(of: model.home, with: "~")) { [model] in
                    model.presentImportDetected(dir)
                })
            }
            item.submenu = sub
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let version = NSMenuItem(title: "QuotaBar v\(QuotaCore.version)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(ClosureMenuItem("Quitter") { NSApp.terminate(nil) })
        return menu
    }
}

// MARK: - Liste défilante

struct TopHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct BottomHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct RowsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    func measureHeight<K: PreferenceKey>(_ key: K.Type) -> some View where K.Value == CGFloat {
        background(GeometryReader { proxy in Color.clear.preference(key: key, value: proxy.size.height) })
    }
}

struct RowFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Cadres des lignes, gardés hors de l'état SwiftUI : le défilement ne provoque aucun rendu,
/// seul un changement de l'ensemble des comptes visibles en provoque un.
final class RowGeometry {
    var frames: [UUID: CGRect] = [:]
    var top: CGFloat = 0
    var height: CGFloat = 0
}

/// Liste des autres comptes : à sa hauteur propre tant qu'elle tient sous le plafond (hauteur
/// visible de l'écran), sinon défilante (NSScrollView natif), avec les points de pagination dans
/// la marge droite. Le défilement manuel est entièrement à l'utilisateur : ni le survol ni la fin
/// d'un défilement ne déplacent le contenu.
struct RowsScroller: View {
    static let space = "rowsContent"

    @ObservedObject var model: AccountsModel
    let rows: [AccountConfig]
    let active: AccountConfig?
    let now: Date
    let maxHeight: CGFloat

    @State private var contentHeight: CGFloat = 0
    @State private var visibleIDs: Set<UUID> = []
    @State private var geometry = RowGeometry()
    /// En dépassement, hauteur de zone faite de lignes entières depuis le haut (RowSnap).
    @State private var snapViewport: CGFloat?
    @State private var scroller = ScrollController()

    var body: some View {
        let overflow = contentHeight > maxHeight + 0.5
        let visible: CGFloat? = contentHeight > 0
            ? (overflow ? min(maxHeight, snapViewport ?? maxHeight) : contentHeight)
            : nil
        ScrollViewReader { proxy in
            // Lignes sur toute la largeur, comme la carte active (même colonne de droite) ; la
            // colonne de points tient dans la marge droite du panneau.
            ZStack(alignment: .trailing) {
                ScrollView(.vertical) {
                    VStack(spacing: 6) {
                        ForEach(rows) { account in
                            AccountRow(model: model, account: account, reference: active, now: now,
                                       expanded: model.expandedID == account.id)
                                .id(account.id)
                                .background(GeometryReader { geo in
                                    Color.clear.preference(key: RowFramesKey.self,
                                                           value: [account.id: geo.frame(in: .named(Self.space))])
                                })
                        }
                    }
                    .coordinateSpace(name: Self.space)
                    // 1 pt de marge : le contour d'une ligne n'est pas rogné au bord de la zone.
                    .padding(.vertical, 1)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: RowsHeightKey.self, value: geo.size.height)
                    })
                    // Signal de défilement côté AppKit : aucun rendu SwiftUI tant que l'ensemble
                    // des comptes visibles ne change pas. Seul un vrai mouvement non automatique
                    // compte comme défilement manuel.
                    .background(ScrollViewHook(controller: scroller) { [model] top, height, moved in
                        if moved, !scroller.animating { model.scrollActivity() }
                        geometry.top = max(0, top - 1)
                        geometry.height = height
                        refreshVisible()
                    })
                }
                .scrollIndicators(.hidden)
                if overflow {
                    PaginationDots(dots: dots(), visible: visibleIDs) { id in
                        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
                    }
                    .offset(x: MenuContent.padding)
                }
            }
            .frame(height: visible)
            .onPreferenceChange(RowsHeightKey.self) { height in
                contentHeight = height
                updateViewport()
            }
            .onPreferenceChange(RowFramesKey.self) { frames in
                geometry.frames = frames
                refreshVisible()
                updateViewport()
            }
            .onChange(of: model.expandedID) { id in
                guard let id else { return }
                // Seul défilement automatique : une fois l'ouverture finie, si le bas de la ligne
                // ouverte sort de la zone, un ajustement minimal, et jamais après un défilement
                // manuel survenu entre-temps.
                let stamp = model.manualScrollCount
                DispatchQueue.main.asyncAfter(deadline: .now() + AccountsModel.expandDuration + 0.03) {
                    guard model.expandedID == id, model.manualScrollCount == stamp,
                          contentHeight > maxHeight + 0.5, let frame = geometry.frames[id] else { return }
                    let bottom = geometry.top + geometry.height - 2
                    guard frame.maxY > bottom + 0.5 else { return }
                    let target = min(frame.minY, frame.maxY + 2 - geometry.height)
                    scroller.scroll(to: max(0, target), duration: 0.2)
                }
            }
        }
    }

    /// Hauteur de zone en dépassement : lignes entières depuis le haut de la liste, sans jamais
    /// toucher au décalage.
    private func updateViewport() {
        let frames = rows.compactMap { geometry.frames[$0.id] }
        guard frames.count == rows.count else { return }
        let overflow = contentHeight > maxHeight + 0.5
        var viewport: CGFloat?
        if overflow {
            let layout = RowSnap.layout(rows: frames.map { Double($0.minY)...Double($0.maxY) },
                                        contentHeight: Double(contentHeight), maxViewport: Double(maxHeight),
                                        focus: nil, currentOffset: 0)
            viewport = CGFloat(layout.viewport)
        }
        if viewport != snapViewport { snapViewport = viewport }
    }

    private func refreshVisible() {
        let ids = PaginationDots.visibleIDs(frames: geometry.frames, top: geometry.top, height: geometry.height)
        if ids != visibleIDs { visibleIDs = ids }
    }

    private func dots() -> [PaginationDots.Dot] {
        rows.map { account in
            let color = model.urgency(account.id, now: now).map { Palette.tone($0.tone) } ?? Palette.muted
            return PaginationDots.Dot(id: account.id, name: account.label, color: color)
        }
    }
}

// MARK: - Boutons d'icône et menus

/// Un seul gabarit pour tous les boutons d'icône : carré de 32 pt, icône centrée, même fond et
/// même contour que les boutons texte. L'action reçoit la vue AppKit du bouton, pour y ancrer
/// un `NSMenu` (un `Menu` SwiftUI colle son étiquette à gauche de son cadre).
struct IconButton: View {
    static let side: CGFloat = 32

    let systemName: String
    var help: String = ""
    var subtle = false
    let action: (NSView?) -> Void

    @State private var anchor = ViewAnchor()

    var body: some View {
        Button {
            action(anchor.view)
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: Self.side, height: Self.side)
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButtonStyle(subtle: subtle))
        .background(AnchorView(anchor: anchor))
        .help(help)
        .accessibilityLabel(help.isEmpty ? systemName : help)
    }
}

struct IconButtonStyle: ButtonStyle {
    var subtle = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(subtle ? Palette.muted : Palette.text)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(subtle ? Color.white.opacity(configuration.isPressed ? 0.10 : 0.0001)
                                 : Palette.surface.opacity(configuration.isPressed ? 0.6 : 1))
            )
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(subtle ? Color.clear : Color.white.opacity(0.12)))
    }
}

/// Référence vers la vue AppKit sous un bouton SwiftUI.
final class ViewAnchor {
    weak var view: NSView?
}

struct AnchorView: NSViewRepresentable {
    let anchor: ViewAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// Élément de menu qui exécute une closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, state: Bool? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        if let state { self.state = state ? .on : .off }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) non utilisé")
    }

    @objc private func run() {
        handler()
    }
}

@MainActor
extension NSMenu {
    /// Ouvre le menu sous la vue, bord gauche aligné ; sous le pointeur si la vue manque.
    func popUp(below view: NSView?) {
        guard let view else {
            popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            return
        }
        let y = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
        popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: y), in: view)
    }
}

struct GlassButtonStyle: ButtonStyle {
    var fill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Palette.text)
            .frame(height: 32)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill.opacity(configuration.isPressed ? 0.6 : 1)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12)))
            .contentShape(Rectangle())
    }
}

// MARK: - Cartes

/// Carte du compte actif.
struct AccountCard: View {
    @ObservedObject var model: AccountsModel
    let account: AccountConfig
    let now: Date

    private var state: AccountPollState? { model.states[account.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            AccountDetails(model: model, account: account, reference: nil, now: now)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("actif dans Claude Code")
                    .font(.system(size: 10, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Palette.accent.opacity(0.22)))
                    .foregroundStyle(Palette.accentText)
                Spacer()
                if let seen = state?.lastGoodAt {
                    Text("vu \(RelativeText.ago(from: seen, now: now))")
                        .font(.system(size: 11)).foregroundStyle(Palette.muted)
                }
            }
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(account.label)
                        .font(.system(size: 20, weight: .bold))
                        .lineLimit(1).truncationMode(.tail)
                    if let plan = PlanText.make(state) { PlanBadge(text: plan) }
                }
                Spacer(minLength: 4)
                IconButton(systemName: "ellipsis", help: "Actions du compte", subtle: true) { anchor in
                    AccountMenu.make(model: model, id: account.id).popUp(below: anchor)
                }
            }
            // Le compte réellement connecté vient d'un autre emplacement que le sien.
            if let slug = model.activeSlug, slug != account.slug {
                Text("via l'emplacement \(slug)")
                    .font(.system(size: 11)).foregroundStyle(Palette.orange)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

/// Problème de l'emplacement de session actif, avec « Réparer » / « Connecter » (login de
/// `claude` dans cet emplacement, fenêtre privée) et « Suivre ce compte » pour un compte non suivi.
struct SlotIssueView: View {
    @ObservedObject var model: AccountsModel
    let issue: SessionSlotIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(issue.message, systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 11)).foregroundStyle(Palette.orange)
                .fixedSize(horizontal: false, vertical: true)
            if issue.repairTitle != nil || issue.followEmail != nil {
                HStack(spacing: 6) {
                    if let title = issue.repairTitle {
                        action(title, help: "Lance claude auth login dans l'emplacement « \(issue.slug) », lien ouvert "
                               + "en fenêtre privée : connectez-vous avec \(issue.expectedEmail ?? "l'e-mail du compte").") {
                            model.presentRepair(issue)
                        }
                    }
                    if let email = issue.followEmail, !model.isDemo {
                        action("Suivre ce compte", help: "Ajoute \(email) aux comptes suivis.") {
                            model.presentFollow(email: email)
                        }
                    }
                }
            }
        }
    }

    private func action(_ title: String, help: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: AccountRow.headerHeight)
                .background(RoundedRectangle(cornerRadius: 6).fill(Palette.orange.opacity(0.22)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.12)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
        .help(help)
    }
}

/// Un autre compte, sur toute la largeur. Réduit : point du pire rythme, nom, mini-barre de la
/// pire fenêtre et %. Survolé : la même ligne d'en-tête, puis les barres complètes, l'écart avec
/// le compte actif et « Basculer ». L'en-tête garde exactement la même place dans les deux états :
/// seule la hauteur sous lui change.
struct AccountRow: View {
    static let headerHeight: CGFloat = 22

    @ObservedObject var model: AccountsModel
    let account: AccountConfig
    let reference: AccountConfig?
    let now: Date
    let expanded: Bool

    private var state: AccountPollState? { model.states[account.id] }

    var body: some View {
        let urgency = model.urgency(account.id, now: now)
        VStack(alignment: .leading, spacing: 0) {
            header(urgency)
            // Détail toujours présent, replié à hauteur nulle : il suit la ligne pendant
            // l'animation au lieu d'apparaître d'un coup à sa place finale.
            AccountDetails(model: model, account: account, reference: reference, now: now, compact: true)
            .padding(.top, 8)
            .frame(height: expanded ? nil : 0, alignment: .top)
            .clipped()
            .opacity(expanded ? 1 : 0)
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(expanded ? Color.white.opacity(0.09) : Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(expanded ? Palette.accent.opacity(0.35) : Color.white.opacity(0.05)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { inside in
            if inside { model.hoverEnter(account.id) } else { model.hoverExit(account.id) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(account.label)
    }

    private func header(_ urgency: AccountUrgency?) -> some View {
        let color = urgency.map { Palette.tone($0.tone) } ?? Palette.muted
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            // Même police et même badge dans les deux états : rien ne se recompose dans l'en-tête
            // pendant l'animation, seule la mini-barre s'efface.
            Text(account.label)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1).truncationMode(.tail)
                .layoutPriority(1)
            if let plan = PlanText.make(state) { PlanBadge(text: plan) }
            if state?.refresh.inProgress != true, state?.lastError != nil || model.connectionState(account.id) != .connected {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Palette.orange)
            }
            Spacer(minLength: 8)
            // Même emplacement dans les deux états : mini-barre réduite, « Basculer » et « … »
            // ouverte. L'en-tête ne bouge pas, seul le contenu de l'emplacement s'échange.
            ZStack(alignment: .trailing) {
                QuotaProgressBar(window: urgency?.window, now: now)
                    .opacity(expanded ? 0 : 1)
                switchControls
                    .opacity(expanded ? 1 : 0)
                    .allowsHitTesting(expanded)
                    .accessibilityHidden(!expanded)
            }
            .frame(width: Self.slotWidth)
            Text(urgency.map { "\(Int($0.percent.rounded()))%" } ?? "–")
                .font(BarTokens.valueFont)
                .foregroundStyle(color)
                .frame(width: BarTokens.percentWidth, alignment: .trailing)
        }
        .frame(height: Self.headerHeight)
    }

    static let slotWidth: CGFloat = 104

    /// « Basculer » compact et menu du compte, à la place de la mini-barre.
    private var switchControls: some View {
        let canSwitch = model.canSwitch(to: account)
        return HStack(spacing: 4) {
            Button {
                model.switchTo(account)
            } label: {
                Label("Basculer", systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: Self.headerHeight)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Palette.accent.opacity(0.26)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.12)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.text)
            .disabled(!canSwitch)
            .opacity(canSwitch ? 1 : 0.45)
            .help(canSwitch ? "Ne concerne que les sessions lancées ensuite."
                            : "Importé hors de ~/.claude-usage : la bascule ne peut pas le viser.")
            SmallIconButton(systemName: "ellipsis", help: "Actions du compte") { anchor in
                AccountMenu.make(model: model, id: account.id).popUp(below: anchor)
            }
        }
        .fixedSize()
    }
}

/// Bouton d'icône de la hauteur d'un en-tête de ligne (22 pt), même gabarit que `IconButton`.
struct SmallIconButton: View {
    let systemName: String
    var help: String = ""
    let action: (NSView?) -> Void

    @State private var anchor = ViewAnchor()

    var body: some View {
        Button {
            action(anchor.view)
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: AccountRow.headerHeight, height: AccountRow.headerHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButtonStyle())
        .background(AnchorView(anchor: anchor))
        .help(help)
        .accessibilityLabel(help.isEmpty ? systemName : help)
    }
}

/// Barres de toutes les fenêtres d'un compte et son erreur éventuelle. Avec `reference`, chaque
/// barre porte l'écart en points avec la même fenêtre de ce compte.
struct AccountDetails: View {
    @ObservedObject var model: AccountsModel
    let account: AccountConfig
    let reference: AccountConfig?
    let now: Date
    /// Carte ouverte d'une ligne : barres fines, erreur sur une ligne (environ 150 pt en tout).
    var compact = false

    private var state: AccountPollState? { model.states[account.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: BarTokens.windowSpacing) {
            connectionRow
            if let snapshot = model.snapshot(for: account.id) {
                if state?.snapshotSource == .yearToken {
                    let viaVault = model.yearTokenFromOnePassword(account)
                    Text(viaVault ? "Jeton 1Password, identité non vérifiée : détail par modèle indisponible"
                                         : "Jeton d'un an, identité non vérifiée : détail par modèle indisponible")
                        .font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .lineLimit(compact ? 1 : 2).truncationMode(.tail)
                        .help(viaVault
                              ? "Jeton d'un an importé de 1Password d'après le champ email de l'élément : il ne donne que "
                                + "la session 5 h et la semaine, sans identité vérifiable."
                              : "Le jeton d'un an ne donne que la session 5 h et la semaine, sans identité vérifiable.")
                }
                if snapshot.isEmpty {
                    Text("Aucun quota renvoyé par l'API pour ce forfait").font(.system(size: 11)).foregroundStyle(Palette.muted)
                }
                ForEach(Array(BarList.bars(snapshot).enumerated()), id: \.offset) { _, row in
                    WindowBarView(bar: row, now: now, deltaVersusActive: delta(for: row.window))
                }
            } else if state?.lastError == nil, state?.refresh.inProgress != true, model.connectionState(account.id) == .connected {
                Text("Lecture en cours…").font(.system(size: 11)).foregroundStyle(Palette.muted)
            }
            if let expiry = expiryText {
                Text(expiry.text).font(.system(size: 10)).foregroundStyle(expiry.warn ? Palette.orange : Palette.muted)
            }
            // Pendant un renouvellement, état discret à la place de l'erreur : le dernier bon
            // instantané reste affiché au-dessus.
            if state?.refresh.inProgress == true {
                refreshingRow
            } else if let error = state?.lastError {
                if compact { compactErrorRow(error) } else { errorRow(error) }
            }
        }
    }

    /// « Connecter » / « Reconnecter » quand la connexion privée manque ou est morte.
    @ViewBuilder
    private var connectionRow: some View {
        let connection = model.connectionState(account.id)
        if let message = connection.message, let title = connection.buttonTitle {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(Palette.orange).font(.system(size: 11))
                Text(message).font(.system(size: 11)).lineLimit(compact ? 1 : 2).truncationMode(.tail)
                Spacer(minLength: 4)
                Button(title) { model.presentConnect(account.id) }
                    .buttonStyle(.borderless).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.accent)
            }
            .help(message)
        }
    }

    /// Fin de la connexion privée, avec avertissement 7 jours avant.
    private var expiryText: (text: String, warn: Bool)? {
        guard model.connectionState(account.id) == .connected else { return nil }
        switch LoginExpiry.evaluate(state?.loginExpiresAt, now: now) {
        case .unknown: return nil
        case .ok(let date): return ("Connexion privée jusqu'au \(Self.day(date))", false)
        case .soon(let date): return ("Connexion privée jusqu'au \(Self.day(date)) : reconnecter bientôt", true)
        case .expired: return ("Connexion privée expirée : reconnecter", true)
        }
    }

    private static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateFormat = "d MMMM yyyy"
        return formatter.string(from: date)
    }

    private var refreshingRow: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Renouvellement du jeton…").font(.system(size: 11)).foregroundStyle(Palette.muted)
        }
        .frame(height: 16)
        .help("claude renouvelle le jeton privé de ce compte en arrière-plan, sans navigateur")
    }

    /// Erreur sur une seule ligne tronquée, le détail en infobulle.
    private func compactErrorRow(_ error: AccountError) -> some View {
        var detail = error.message
        if case .rateLimited = error, let seen = state?.lastGoodAt {
            detail += " — chiffres vus \(RelativeText.ago(from: seen, now: now))"
        }
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.orange).font(.system(size: 10))
            Text(detail).font(.system(size: 11)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            action(for: error)
        }
        .frame(height: 16)
        .help(detail)
    }

    /// « Reconnecter » seulement pour un login vraiment mort (`ReconnectRule`) : un jeton
    /// expiré ou refusé se renouvelle seul.
    @ViewBuilder
    private func action(for error: AccountError) -> some View {
        switch error {
        case _ where ReconnectRule.shouldOffer(error) && model.connectionState(account.id) == .connected:
            Button("Reconnecter") { model.presentConnect(account.id) }
                .buttonStyle(.borderless).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.accent)
        case .keychainInteractionRequired, .keychainDenied:
            Button("Autoriser l'accès") { model.authorizeKeychain(for: account.id) }
                .buttonStyle(.borderless).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.accent)
                .help("Repli : /usr/bin/security a échoué ; ouvre l'invite système du trousseau")
        default:
            EmptyView()
        }
    }

    private func errorRow(_ error: AccountError) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.orange).font(.system(size: 11))
            VStack(alignment: .leading, spacing: 1) {
                Text(error.message).font(.system(size: 11))
                if case .rateLimited = error, let seen = state?.lastGoodAt {
                    Text("chiffres vus \(RelativeText.ago(from: seen, now: now))").font(.system(size: 10)).foregroundStyle(Palette.muted)
                }
            }
            Spacer()
            action(for: error)
        }
    }

    /// Écart en points avec la même fenêtre du compte de référence.
    private func delta(for window: QuotaWindow) -> Double? {
        guard let reference, let snapshot = model.snapshot(for: reference.id) else { return nil }
        let match: QuotaWindow?
        switch window.kind {
        case .session: match = snapshot.session
        case .weekly: match = snapshot.weekly
        case .scoped: match = snapshot.scoped.first { $0.label == window.label }
        }
        return match.map { window.percent - $0.percent }
    }
}

struct PlanBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(Capsule().fill(Palette.accent.opacity(0.22)))
            .foregroundStyle(Palette.accentText)
            .fixedSize()
    }
}

enum PlanText {
    /// « Max 20x », « Pro » ; nil sans forfait connu.
    static func make(_ state: AccountPollState?) -> String? {
        guard let plan = state?.subscriptionType, !plan.isEmpty else { return nil }
        let name = plan.prefix(1).uppercased() + plan.dropFirst()
        if let tier = state?.rateLimitTier, let multiplier = tier.split(separator: "_").last, multiplier.hasSuffix("x") {
            return "\(name) \(multiplier)"
        }
        return name
    }
}

@MainActor
enum AccountMenu {
    static func make(model: AccountsModel, id: UUID) -> NSMenu {
        let menu = NSMenu()
        let connection = model.connectionState(id)
        menu.addItem(ClosureMenuItem(connection == .needsConnect ? "Connecter…" : "Reconnecter…") { model.presentConnect(id) })
        menu.addItem(ClosureMenuItem("Modifier l'e-mail…") { model.presentEditEmail(id) })
        if model.accounts.first(where: { $0.id == id })?.email != nil, !model.isDemo, model.hasServiceAccount {
            // Un passage déjà en cours n'est pas doublé : celui-ci attend son tour.
            menu.addItem(ClosureMenuItem("Importer depuis 1Password") { model.importFromOnePassword([id]) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Retirer…") { model.presentRemove(id) })
        return menu
    }
}

// MARK: - Barres

/// Jetons de la barre de quota : seule source de son apparence, aucune vue ne les redéfinit.
enum BarTokens {
    static let height: CGFloat = 8
    static let radius: CGFloat = 4
    static let track = Color.white.opacity(0.10)
    static let tickWidth: CGFloat = 2
    /// Dépassement du curseur de rythme au-dessus et au-dessous de la piste.
    static let tickOverhang: CGFloat = 3
    static let tick = Color.white
    /// Largeur minimale d'un remplissage non nul, pour qu'1 % reste visible.
    static let minimumFill: CGFloat = 3
    /// Hauteur occupée, curseur compris.
    static var frameHeight: CGFloat { height + 2 * tickOverhang }

    // Mise en page d'une fenêtre (carte active et ligne ouverte).
    static let titleFont = Font.system(size: 12)
    static let valueFont = Font.system(size: 12, weight: .semibold).monospacedDigit()
    static let deltaFont = Font.system(size: 11, weight: .semibold).monospacedDigit()
    static let footFont = Font.system(size: 10).monospacedDigit()
    static let lineSpacing: CGFloat = 3
    static let windowSpacing: CGFloat = 8
    /// Colonne de droite (%), commune à toutes les cartes et lignes.
    static let percentWidth: CGFloat = 38
}

/// La barre de quota, unique : piste, remplissage à la couleur de la tonalité, curseur de rythme.
/// Sans pourcentage (fenêtre absente), piste vide.
struct QuotaProgressBar: View {
    let percent: Double?
    /// Part du temps écoulé (0 à 1), nil sans reset connu.
    let elapsed: Double?
    let color: Color

    init(percent: Double?, elapsed: Double?, color: Color) {
        self.percent = percent
        self.elapsed = elapsed
        self.color = color
    }

    init(window: QuotaWindow?, now: Date) {
        let color = window.map { Palette.tone(WindowTones.tone(of: $0, now: now)) } ?? Palette.muted
        self.init(percent: window?.percent,
                  elapsed: window.flatMap { Pace(window: $0, now: now)?.elapsedFraction },
                  color: color)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                // Le remplissage part du bord gauche et prend la forme de la piste.
                ZStack(alignment: .leading) {
                    Rectangle().fill(BarTokens.track)
                    if let percent {
                        Rectangle().fill(color).frame(width: Self.fillWidth(percent: percent, width: width))
                    }
                }
                .frame(height: BarTokens.height)
                .clipShape(RoundedRectangle(cornerRadius: BarTokens.radius, style: .continuous))
                if let elapsed {
                    RoundedRectangle(cornerRadius: BarTokens.tickWidth / 2)
                        .fill(BarTokens.tick)
                        .frame(width: BarTokens.tickWidth, height: BarTokens.frameHeight)
                        .shadow(color: .black.opacity(0.4), radius: 1)
                        .offset(x: min(width - BarTokens.tickWidth, max(0, width * CGFloat(elapsed) - BarTokens.tickWidth / 2)))
                }
            }
            .frame(height: BarTokens.frameHeight)
        }
        .frame(height: BarTokens.frameHeight)
    }

    static func fillWidth(percent: Double, width: CGFloat) -> CGFloat {
        let clamped = min(max(percent, 0), 100)
        guard clamped > 0, width > 0 else { return 0 }
        return min(width, max(BarTokens.minimumFill, width * CGFloat(clamped / 100)))
    }
}

/// Une fenêtre, mise en page unique pour la carte active et la ligne ouverte :
/// libellé, écart au rythme et % ; la barre sur toute la largeur ; début, projection et reset.
struct WindowBarView: View {
    let bar: BarList.Bar
    let now: Date
    /// Écart avec la même fenêtre du compte actif, en infobulle.
    let deltaVersusActive: Double?

    var body: some View {
        let window = bar.window
        let pace = Pace(window: window, now: now)
        let color = Palette.tone(WindowTones.tone(of: window, now: now))
        VStack(alignment: .leading, spacing: BarTokens.lineSpacing) {
            HStack(spacing: 8) {
                Text(bar.title).font(BarTokens.titleFont).foregroundStyle(Palette.text.opacity(0.8)).lineLimit(1)
                Spacer(minLength: 4)
                if let pace {
                    Text(pace.deltaLabel)
                        .font(BarTokens.deltaFont)
                        .foregroundStyle(color)
                        .help(Self.help(pace: pace, versusActive: deltaVersusActive))
                }
                Text("\(Int(window.percent.rounded()))%")
                    .font(BarTokens.valueFont)
                    .foregroundStyle(color)
                    .frame(width: BarTokens.percentWidth, alignment: .trailing)
            }
            .frame(height: 15)
            QuotaProgressBar(window: window, now: now)
            HStack(spacing: 4) {
                if let pace {
                    Text(Self.stamp(pace.start, kind: window.kind, now: now))
                    Spacer(minLength: 4)
                    Text(pace.projectionText).foregroundStyle(pace.projection == .onPace ? Palette.muted : color.opacity(0.9))
                    Spacer(minLength: 4)
                    Text(Self.stamp(pace.end, kind: window.kind, now: now))
                } else {
                    Text("reset inconnu")
                    Spacer()
                }
            }
            .font(BarTokens.footFont)
            .foregroundStyle(Palette.muted)
            .lineLimit(1)
            .frame(height: 12)
        }
        .accessibilityElement(children: .combine)
    }

    static func deltaText(_ delta: Double) -> String {
        let rounded = Int(delta.rounded())
        if rounded == 0 { return "= actif" }
        return rounded > 0 ? "+\(rounded) pts" : "−\(-rounded) pts"
    }

    /// Infobulle de l'écart : rythme, puis écart avec le compte actif s'il y en a un.
    static func help(pace: Pace, versusActive: Double?) -> String {
        var text = "Écart au rythme : \(pace.deltaLabel) (usage \(Int(pace.percent.rounded())) %, temps écoulé \(Int(pace.elapsedPercent.rounded())) %)"
        if let versusActive { text += "\nÉcart avec le compte actif : \(deltaText(versusActive))" }
        return text
    }

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "EEE HH:mm"
        return f
    }()

    /// « 20:00 » pour la session, « jeu. 18:00 » pour l'hebdo.
    static func stamp(_ date: Date, kind: QuotaKind, now: Date) -> String {
        if kind == .session, Calendar.current.isDate(date, inSameDayAs: now) { return time.string(from: date) }
        return dayTime.string(from: date)
    }
}

// MARK: - Capture

/// Diagnostic : avec `QUOTABAR_SNAPSHOT=/chemin.png`, le popover est rendu en image après chaque
/// lecture (hors écran, sans flou). `QUOTABAR_FORCE_HOVER=<slug>` ouvre une ligne.
@MainActor
enum PopoverSnapshot {
    static func renderIfRequested(model: AccountsModel) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["QUOTABAR_SNAPSHOT"], !path.isEmpty else { return }
        let content = ZStack {
            LinearGradient(colors: [Color(hex: 0x2A2440), Color(hex: 0x4B3A6E), Color(hex: 0x2B4B5A)], startPoint: .topLeading, endPoint: .bottomTrailing)
            MenuContent(model: model)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.1)))
                .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                .padding(28)
        }
        .fixedSize()
        .environment(\.isSnapshot, true)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write(Data("QuotaBar : rendu du popover impossible\n".utf8))
            return
        }
        try? png.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
#endif
