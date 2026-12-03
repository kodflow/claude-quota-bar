import Foundation

/// Ce que l'app retient du JSON d'identifiants de Claude Code (`claudeAiOauth`).
///
/// Le jeton n'apparaît jamais dans `description` : la valeur ne doit pas finir dans un journal.
public struct OAuthCredentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accessToken: String
    public let expiresAt: Date?
    public let subscriptionType: String?
    public let rateLimitTier: String?
    /// Faux quand `refreshToken` est vide ou absent : le login est mort, il faut `/login`.
    public let hasRefreshToken: Bool

    public init(accessToken: String, expiresAt: Date?, subscriptionType: String?, rateLimitTier: String?, hasRefreshToken: Bool) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
        self.hasRefreshToken = hasRefreshToken
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }

    public var description: String {
        "OAuthCredentials(token: <masqué>, expiresAt: \(expiresAt.map(RFC3339.format) ?? "?"), plan: \(subscriptionType ?? "?"))"
    }

    public var debugDescription: String { description }
}

public enum CredentialsDecodingError: Error, Equatable, CustomStringConvertible {
    case notJSON
    case missingOAuthBlock
    /// L'entrée déborde dans `<service>-overflow-*` (au-delà de 4032 octets) : non pris en charge.
    case overflowNotSupported
    case missingAccessToken

    public var description: String {
        switch self {
        case .notJSON: return "identifiants illisibles (JSON invalide)"
        case .missingOAuthBlock: return "pas de login claude.ai dans ce dossier"
        case .overflowNotSupported: return "entrée trousseau en débordement, non prise en charge"
        case .missingAccessToken: return "jeton vide : relancer /login dans claude"
        }
    }
}

public enum OAuthCredentialsDecoder {
    /// Décode le JSON stocké par Claude Code (trousseau ou `.credentials.json`).
    public static func decode(_ data: Data) throws -> OAuthCredentials {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CredentialsDecodingError.notJSON
        }
        guard let oauth = root["claudeAiOauth"] as? [String: Any] else {
            if root["keychainOverflow"] != nil { throw CredentialsDecodingError.overflowNotSupported }
            throw CredentialsDecodingError.missingOAuthBlock
        }
        guard let token = oauth["accessToken"] as? String, !token.isEmpty else {
            throw CredentialsDecodingError.missingAccessToken
        }
        // expiresAt est en millisecondes depuis l'epoch.
        let expiresAt = UsageDecoder.number(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        let refresh = oauth["refreshToken"] as? String
        return OAuthCredentials(
            accessToken: token,
            expiresAt: expiresAt,
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String,
            hasRefreshToken: !(refresh ?? "").isEmpty
        )
    }
}
