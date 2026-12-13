import Foundation

// Règles pures autour du trousseau : quand une invite système est permise, que faire quand
// `/usr/bin/security` échoue, quoi journaliser et sous quelle forme. Aucun appel à Security ici :
// la partie macOS (`KeychainAccess`, `SecurityTool`, `KeychainLog`) applique ces règles.

/// Voie d'accès à un élément : l'outil `/usr/bin/security` (qui figure dans l'ACL des entrées de
/// Claude Code et des éléments de l'app) ou Security.framework (au nom du processus QuotaBar).
public enum KeychainPath: String, Sendable, Equatable {
    case tool
    case framework
}

/// Nature de l'accès : les attributs seuls, la donnée protégée par l'ACL, ou une écriture.
public enum KeychainOperation: String, Sendable, Equatable {
    case attributes
    case data
    case delete
    case add
}

/// Issue d'un accès, sans aucune valeur.
public enum KeychainStatus: Sendable, Equatable {
    /// Code de sortie de `security`.
    case exit(Int32)
    /// `security` n'a pas répondu dans le délai.
    case timedOut
    /// `security` n'a pas pu être lancé.
    case launchFailed
    /// `security` a réussi mais n'a rien écrit.
    case emptyOutput
    /// OSStatus de Security.framework.
    case osStatus(Int32)

    /// Code de sortie de `security` pour errSecItemNotFound.
    public static let toolNotFoundExit: Int32 = 44
    /// errSecSuccess.
    public static let success: Int32 = 0
    /// errSecItemNotFound.
    public static let itemNotFound: Int32 = -25300

    /// Vrai si l'élément n'existe pas (pas un refus ni un délai).
    public var isNotFound: Bool {
        switch self {
        case .exit(let code): return code == Self.toolNotFoundExit
        case .osStatus(let code): return code == Self.itemNotFound
        default: return false
        }
    }

    public var isSuccess: Bool {
        switch self {
        case .exit(let code): return code == 0
        case .osStatus(let code): return code == Self.success
        default: return false
        }
    }

    /// Forme journalisée : `exit:36`, `timeout`, `osstatus:-25308`…
    public var label: String {
        switch self {
        case .exit(let code): return "exit:\(code)"
        case .timedOut: return "timeout"
        case .launchFailed: return "launch-failed"
        case .emptyOutput: return "empty"
        case .osStatus(let code): return "osstatus:\(code)"
        }
    }
}

/// Que faire quand `security` n'a pas rendu la donnée.
public enum KeychainToolFailureAction: Sendable, Equatable {
    /// L'élément n'existe pas : aucun repli.
    case notFound
    /// Geste explicite : repli Security.framework, invite système permise.
    case frameworkWithPrompt
    /// Hors geste : AUCUN appel au framework pour la donnée ; l'app affiche « Autoriser l'accès ».
    case requireGesture
}

public enum KeychainPolicy {
    /// Une invite système (ACL ou déverrouillage) n'est permise que sur geste explicite.
    public static func allowsPrompt(gesture: Bool) -> Bool { gesture }

    /// Après un échec de `security` sur une lecture de donnée. Hors geste, le framework n'est pas
    /// appelé du tout : une lecture silencieuse au nom de QuotaBar n'aboutit de toute façon jamais
    /// sur une entrée dont l'ACL ne nomme que `security` (ou une ancienne signature ad hoc de
    /// l'app), et ne pas l'appeler ne dépend plus de l'efficacité d'un garde.
    public static func afterToolFailure(_ status: KeychainStatus, gesture: Bool) -> KeychainToolFailureAction {
        if status.isNotFound { return .notFound }
        return gesture ? .frameworkWithPrompt : .requireGesture
    }

    /// Ce qui va au journal : tout échec de `security`, tout accès framework à la donnée ou en
    /// écriture (réussi ou non), et les lectures d'attributs qui échouent pour une autre raison que
    /// l'absence de l'élément (elles tournent à chaque tour, leur succès n'apprend rien).
    public static func shouldLog(path: KeychainPath, operation: KeychainOperation, status: KeychainStatus) -> Bool {
        switch path {
        case .tool:
            return !status.isSuccess
        case .framework:
            guard operation == .attributes else { return true }
            return !status.isSuccess && !status.isNotFound
        }
    }
}

/// Une ligne de `~/Library/Logs/QuotaBar/keychain.log`. Jamais de valeur, jamais de jeton, ni le
/// compte de l'élément (un e-mail pour le jeton d'un an) : le nom du service suffit à le retrouver.
public struct KeychainLogEntry: Sendable, Equatable {
    public var at: Date
    public var service: String
    public var path: KeychainPath
    public var operation: KeychainOperation
    public var status: KeychainStatus
    public var gesture: Bool

    /// Longueur maximale du nom de service journalisé.
    public static let maxServiceLength = 200

    public init(at: Date, service: String, path: KeychainPath, operation: KeychainOperation,
                status: KeychainStatus, gesture: Bool) {
        self.at = at
        self.service = service
        self.path = path
        self.operation = operation
        self.status = status
        self.gesture = gesture
    }

    public var line: String {
        "\(RFC3339.format(at)) service=\(Self.quote(service)) path=\(path.rawValue) op=\(operation.rawValue)"
            + " status=\(status.label) gesture=\(gesture ? "yes" : "no")\n"
    }

    /// Entre guillemets, échappé, sur une seule ligne et borné.
    static func quote(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars.prefix(maxServiceLength) {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += "?"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"" + out + "\""
    }
}

/// Taille bornée : au-delà de `limit`, le journal courant devient `keychain.log.1` (l'ancien est
/// écrasé) et un nouveau commence.
public enum KeychainLogRotation {
    public static let limit = 256 * 1024

    public static func shouldRotate(existingSize: Int, incoming: Int, limit: Int = limit) -> Bool {
        existingSize > 0 && existingSize + incoming > limit
    }
}

/// Lecture d'une valeur du trousseau qui distingue l'absence d'un échec : un échec ne doit jamais
/// être pris pour « aucun jeton rangé ».
public enum KeychainRead<Value: Sendable>: Sendable {
    case found(Value)
    case absent
    case unreadable

    public var value: Value? {
        if case .found(let value) = self { return value }
        return nil
    }
}

extension KeychainRead: Equatable where Value: Equatable {}

extension OnePasswordTrigger {
    /// Déclencheurs nés d'un geste de l'utilisateur (bouton, formulaire, jeton collé) : seuls
    /// ceux-là peuvent ouvrir une invite du trousseau.
    public var isExplicitGesture: Bool {
        switch self {
        case .manual, .accountAdded, .rotation: return true
        case .startup, .unauthorized, .resync: return false
        }
    }
}

extension OnePasswordRules {
    /// Comme `shouldReplace`, mais un jeton rangé ILLISIBLE n'est jamais pris pour un jeton
    /// absent lors d'un passage automatique : rien n'est écrit (l'écriture remplacerait un élément
    /// qu'on n'a pas pu lire, et pourrait ouvrir une invite au lancement).
    public static func shouldStore(current: KeychainRead<String>, with secret: YearTokenSecret,
                                   trigger: OnePasswordTrigger) -> Bool {
        switch current {
        case .unreadable:
            return trigger.isExplicitGesture
        case .absent:
            return shouldReplace(current: nil, with: secret, trigger: trigger)
        case .found(let value):
            return shouldReplace(current: value, with: secret, trigger: trigger)
        }
    }
}
