import Foundation

/// Une seule lecture à la fois par compte, sans perdre un geste explicite : une lecture
/// autorisée (« Autoriser l'accès », invite trousseau permise) demandée pendant une lecture en
/// cours est mise en attente et rejouée dès que celle-ci finit.
public struct PollGate: Sendable, Equatable {
    public private(set) var running: Set<UUID> = []
    public private(set) var queuedAuthorized: Set<UUID> = []

    public init() {}

    /// Vrai si la lecture peut partir tout de suite ; sinon une demande autorisée est retenue.
    public mutating func enter(_ id: UUID, allowUI: Bool) -> Bool {
        guard !running.contains(id) else {
            if allowUI { queuedAuthorized.insert(id) }
            return false
        }
        running.insert(id)
        return true
    }

    /// Fin d'une lecture. Vrai si une lecture autorisée attendait : elle part aussitôt, la
    /// place restant prise (aucune lecture automatique ne peut s'intercaler).
    public mutating func leave(_ id: UUID) -> Bool {
        if queuedAuthorized.remove(id) != nil { return true }
        running.remove(id)
        return false
    }

    /// Compte retiré : rien ne reste en attente pour lui.
    public mutating func forget(_ id: UUID) {
        running.remove(id)
        queuedAuthorized.remove(id)
    }
}

/// Fin du flux de login : un nouveau compte est enregistré dès que le flux aboutit, qu'il
/// s'agisse d'un vrai login ou d'un simple renouvellement (dossier réutilisé après un retrait,
/// dont le jeton était encore valide). Un compte existant est seulement relu.
public enum LoginCompletion {
    public static func registersAccount(outcome: LoginOutcome, isNew: Bool) -> Bool {
        isNew && outcome != .pending
    }
}
