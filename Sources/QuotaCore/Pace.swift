import Foundation

/// Couleur d'une fenêtre selon l'écart entre l'usage et le temps écoulé.
public enum PaceTone: Int, Sendable, Equatable, Comparable, CaseIterable {
    /// Usage ≤ temps écoulé.
    case green
    /// Jusqu'à 10 points d'avance.
    case yellow
    /// Jusqu'à 25 points d'avance.
    case orange
    /// Au-delà de 25 points.
    case red

    public static func < (lhs: PaceTone, rhs: PaceTone) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Écart en points (usage − temps écoulé) → couleur.
    public init(delta: Double) {
        switch delta {
        case ...0: self = .green
        case ...10: self = .yellow
        case ...25: self = .orange
        default: self = .red
        }
    }

    /// Sans `resets_at`, pas de rythme : repli sur le seul pourcentage.
    public init(percentOnly percent: Double) {
        switch percent {
        case ..<50: self = .green
        case ..<75: self = .yellow
        case ..<90: self = .orange
        default: self = .red
        }
    }
}

/// Ce que donne le rythme actuel d'ici au reset.
public enum PaceProjection: Sendable, Equatable {
    /// Usage ≤ temps écoulé : le quota tient jusqu'au reset.
    case onPace
    /// Le quota sera épuisé dans `TimeInterval` secondes au rythme moyen depuis le début.
    case exhaustsIn(TimeInterval)
    /// Déjà à 100 % ou plus.
    case exhausted
}

/// Rythme d'une fenêtre : où en est le temps, où en est l'usage, ce que ça donne.
public struct Pace: Sendable, Equatable {
    public let start: Date
    public let end: Date
    /// Part du temps écoulée, de 0 à 1.
    public let elapsedFraction: Double
    public let percent: Double

    /// Durée d'une fenêtre selon sa nature : 5 h pour la session, 7 j pour l'hebdo.
    public static func duration(of kind: QuotaKind) -> TimeInterval {
        kind == .session ? 5 * 3600 : 7 * 24 * 3600
    }

    public init(percent: Double, resetsAt: Date, duration: TimeInterval, now: Date) {
        self.percent = percent
        end = resetsAt
        start = resetsAt.addingTimeInterval(-duration)
        let remaining = resetsAt.timeIntervalSince(now)
        elapsedFraction = min(1, max(0, 1 - remaining / duration))
    }

    /// nil quand l'API n'a pas donné de reset.
    public init?(window: QuotaWindow, now: Date) {
        guard let resetsAt = window.resetsAt else { return nil }
        self.init(percent: window.percent, resetsAt: resetsAt, duration: Self.duration(of: window.kind), now: now)
    }

    /// Temps écoulé en points de pourcentage (0 à 100).
    public var elapsedPercent: Double { elapsedFraction * 100 }

    /// Usage moins temps écoulé, en points : positif = en avance sur le rythme.
    public var delta: Double { percent - elapsedPercent }

    /// Une fenêtre à 100 % est épuisée et bloque le compte : rouge quel que soit le rythme.
    public var tone: PaceTone { percent >= 100 ? .red : PaceTone(delta: delta) }

    /// Étiquette de l'écart au rythme, tirée de `delta` comme la couleur et la projection :
    /// « +7 pts », « −9 pts », « 0 pt ».
    public var deltaLabel: String {
        let rounded = Int(delta.rounded())
        if rounded == 0 { return "0 pt" }
        let unit = abs(rounded) == 1 ? "pt" : "pts"
        return rounded > 0 ? "+\(rounded) \(unit)" : "−\(-rounded) \(unit)"
    }

    public var projection: PaceProjection {
        if percent >= 100 { return .exhausted }
        if percent <= elapsedPercent { return .onPace }
        // Au moins une minute écoulée, pour ne pas diviser par un temps quasi nul.
        let elapsed = max(60, end.timeIntervalSince(start) * elapsedFraction)
        let rate = percent / elapsed
        return .exhaustsIn((100 - percent) / rate)
    }

    /// Texte de projection : « dans le rythme », « épuisé dans 12 min à ce rythme ».
    public var projectionText: String {
        switch projection {
        case .onPace: return "dans le rythme"
        case .exhausted: return "épuisé"
        case .exhaustsIn(let seconds):
            return "épuisé dans \(RelativeText.duration(seconds)) à ce rythme"
        }
    }
}

/// Urgence d'un compte : la fenêtre la plus en avance sur son rythme.
public struct AccountUrgency: Sendable, Equatable {
    /// Écart en points de la pire fenêtre ; sans reset connu, son pourcentage moins 100.
    public let score: Double
    /// Pourcentage de cette fenêtre.
    public let percent: Double
    public let tone: PaceTone
    /// La fenêtre retenue, pour la mini-barre d'une ligne réduite.
    public let window: QuotaWindow?

    public init(score: Double, percent: Double, tone: PaceTone, window: QuotaWindow? = nil) {
        self.score = score
        self.percent = percent
        self.tone = tone
        self.window = window
    }

    public init?(snapshot: UsageSnapshot, now: Date) {
        var best: AccountUrgency?
        for window in snapshot.windows {
            let candidate: AccountUrgency
            if window.percent >= 100 {
                // Fenêtre épuisée : toujours le pire rythme du compte, devant tout écart.
                candidate = AccountUrgency(score: 100 + window.percent, percent: window.percent, tone: .red, window: window)
            } else if let pace = Pace(window: window, now: now) {
                candidate = AccountUrgency(score: pace.delta, percent: window.percent, tone: pace.tone, window: window)
            } else {
                candidate = AccountUrgency(score: window.percent - 100, percent: window.percent,
                                           tone: PaceTone(percentOnly: window.percent), window: window)
            }
            if best == nil || candidate.score > best!.score { best = candidate }
        }
        guard let best else { return nil }
        self = best
    }
}

/// Couleur de chaque fenêtre d'un compte, pour les puces de la barre de menus.
public enum WindowTones {
    /// Une couleur par fenêtre exposée, session d'abord, puis semaine et semaines par modèle.
    /// Sans données, deux puces grises (nil) : session et semaine.
    public static func of(_ snapshot: UsageSnapshot?, now: Date) -> [PaceTone?] {
        guard let snapshot, !snapshot.isEmpty else { return [nil, nil] }
        return snapshot.windows.map { tone(of: $0, now: now) }
    }

    public static func tone(of window: QuotaWindow, now: Date) -> PaceTone {
        Pace(window: window, now: now)?.tone ?? PaceTone(percentOnly: window.percent)
    }
}

/// Ordre d'affichage figé : les identifiants déjà placés gardent leur rang, ceux qui
/// disparaissent sont retirés et les nouveaux s'ajoutent à la fin, dans l'ordre proposé.
public enum StableOrder {
    public static func merge<ID: Hashable>(frozen: [ID], current: [ID]) -> [ID] {
        let present = Set(current)
        let kept = frozen.filter { present.contains($0) }
        let known = Set(kept)
        return kept + current.filter { !known.contains($0) }
    }
}

/// Puces de la barre de menus : celles du compte actif, une par fenêtre dans l'ordre des barres
/// du popover (session, semaine, semaines par modèle), de la même couleur que ces barres.
/// L'ancien réglage « afficher le plus chargé » faisait montrer un autre compte que la carte
/// active : les puces ne suivent plus que le compte actif.
public enum MenuBarSelection {
    /// Le compte actif ; à défaut, le seul compte suivi s'il n'y en a qu'un. Jamais un autre
    /// compte pris au hasard : sans compte actif connu, les puces restent grises.
    public static func account(accounts: [AccountConfig], active: AccountConfig?) -> AccountConfig? {
        active ?? (accounts.count == 1 ? accounts.first : nil)
    }

    /// Une puce par barre de `BarList.bars`, de la couleur de cette barre ; deux puces grises
    /// sans données.
    public static func tones(_ snapshot: UsageSnapshot?, now: Date) -> [PaceTone?] {
        guard let snapshot, !snapshot.isEmpty else { return [nil, nil] }
        // Session absente : puce grise (nil), comme sa barre vide.
        return BarList.bars(snapshot).map { $0.tone(now: now) }
    }
}

/// Liste ordonnée des barres d'un compte, seule source des barres du popover et des puces de
/// la barre de menus : session 5 h toujours en premier, semaine, puis une semaine par modèle.
/// `is_active` n'entre pas en compte : il ne dit pas qu'une fenêtre est vide (relevé,
/// session à 1 % et Fable avec `is_active: false`, toutes deux réelles).
public enum BarList {
    public struct Bar: Equatable, Sendable {
        public let title: String
        /// Nil pour une session que l'API n'a pas renvoyée : barre vide grise, sans pourcentage.
        public let window: QuotaWindow?
        /// Explication de la barre vide.
        public let emptyNote: String?

        /// Couleur de la barre et de sa puce ; nil (gris) pour une fenêtre absente.
        public func tone(now: Date) -> PaceTone? { window.map { WindowTones.tone(of: $0, now: now) } }
    }

    public static let sessionTitle = "Session 5 h"
    public static let noSession = "aucune session en cours"
    public static let sessionBlocked = "bloquée par la semaine"

    public static func bars(_ snapshot: UsageSnapshot) -> [Bar] {
        guard !snapshot.isEmpty else { return [] }
        var bars: [Bar] = []
        if let session = snapshot.session {
            bars.append(Bar(title: sessionTitle, window: session, emptyNote: nil))
        } else {
            let blocked = (snapshot.weekly?.percent ?? 0) >= 100
            bars.append(Bar(title: sessionTitle, window: nil, emptyNote: blocked ? sessionBlocked : noSession))
        }
        if let weekly = snapshot.weekly { bars.append(Bar(title: "Semaine", window: weekly, emptyNote: nil)) }
        for window in snapshot.scoped {
            bars.append(Bar(title: "Semaine \(window.label.capitalized)", window: window, emptyNote: nil))
        }
        return bars
    }
}

/// Hauteur et décalage cibles de la liste défilante : aucune ligne, ouverte ou réduite, n'est
/// jamais coupée. Sous le plafond, la liste prend la hauteur de son contenu, sans défilement.
/// Au-delà, la zone commence sur le haut d'une ligne et finit sur le bas d'une ligne : sa hauteur
/// est celle des lignes entières qui tiennent sous le plafond, et une ligne qui ne tient pas
/// entière sort complètement de la vue.
public enum RowSnap {
    public struct Layout: Equatable, Sendable {
        /// Hauteur de la zone visible.
        public let viewport: Double
        /// Décalage de défilement (haut de la zone, en coordonnées du contenu).
        public let offset: Double

        public init(viewport: Double, offset: Double) {
            self.viewport = viewport
            self.offset = offset
        }
    }

    /// - Parameters:
    ///   - rows: cadre vertical de chaque ligne dans la pile (sans la marge), dans l'ordre.
    ///   - contentHeight: hauteur du contenu, marges comprises.
    ///   - maxViewport: hauteur maximale de la zone (plafond du panneau).
    ///   - margin: marge au-dessus de la première ligne et sous la dernière.
    ///   - focus: ligne à garder entière en vue (ligne ouverte), nil après un défilement manuel.
    ///   - currentOffset: décalage actuel ; la cible la plus proche est retenue.
    public static func layout(rows: [ClosedRange<Double>], contentHeight: Double, maxViewport: Double,
                              margin: Double = 1, focus: Int?, currentOffset: Double) -> Layout {
        guard contentHeight > maxViewport, !rows.isEmpty else { return Layout(viewport: contentHeight, offset: 0) }
        // Dernière ligne entière quand la zone commence sur la ligne i.
        func last(from i: Int) -> Int {
            var j = i
            while j + 1 < rows.count, rows[j + 1].upperBound - rows[i].lowerBound + 2 * margin <= maxViewport { j += 1 }
            return j
        }
        func layout(from i: Int) -> Layout {
            let height = rows[last(from: i)].upperBound - rows[i].lowerBound + 2 * margin
            return Layout(viewport: min(maxViewport, height), offset: rows[i].lowerBound)
        }
        // Au-delà de la première ligne qui mène jusqu'en bas, la zone ne ferait que rétrécir.
        let bottom = rows.indices.first { last(from: $0) == rows.count - 1 } ?? rows.count - 1
        var candidates = Array(0...bottom)
        if let focus, rows.indices.contains(focus) {
            let fitting = candidates.filter { $0 <= focus && last(from: $0) >= focus }
            candidates = fitting.isEmpty ? [focus] : fitting
        }
        let best = candidates.min { abs(rows[$0].lowerBound - currentOffset) < abs(rows[$1].lowerBound - currentOffset) }!
        return layout(from: best)
    }
}
