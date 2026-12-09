import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Identité renvoyée par `GET /api/oauth/profile` : seuls l'e-mail et l'uuid du compte comptent.
public struct OAuthProfile: Sendable, Equatable {
    public var email: String
    public var uuid: String?

    public init(email: String, uuid: String?) {
        self.email = email
        self.uuid = uuid
    }
}

/// Décodeur tolérant du profil : `account.email` (ou `email_address`), `account.uuid`.
public enum ProfileDecoder {
    public static func decode(_ data: Data) -> OAuthProfile? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let account = (root["account"] as? [String: Any]) ?? root
        let email = (account["email"] as? String) ?? (account["email_address"] as? String)
        guard let email, !email.isEmpty else { return nil }
        let uuid = (account["uuid"] as? String) ?? (account["account_uuid"] as? String)
        return OAuthProfile(email: email, uuid: uuid)
    }
}

/// Client de `GET https://api.anthropic.com/api/oauth/profile` (lecture seule, Bearer).
public struct ProfileClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    private let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public static func request(token: String) -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(UsageClient.betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("QuotaBar/\(QuotaCore.version)", forHTTPHeaderField: "User-Agent")
        return request
    }

    public func fetch(token: String) async -> Result<OAuthProfile, UsageFetchError> {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(Self.request(token: token))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
        switch response.statusCode {
        case 200..<300:
            guard let profile = ProfileDecoder.decode(data) else { return .failure(.decoding) }
            return .success(profile)
        case 401: return .failure(.unauthorized)
        case 403: return .failure(.forbidden)
        case 429: return .failure(.rateLimited(retryAfter: nil))
        default: return .failure(.http(status: response.statusCode))
        }
    }
}

/// Comparaison d'e-mails : casse et espaces ignorés.
public enum EmailIdentity {
    public static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let l = normalize(lhs)
        return !l.isEmpty && l == normalize(rhs)
    }

    /// Forme minimale d'une adresse : un `@` entre deux parties non vides, sans espace.
    public static func isPlausible(_ email: String) -> Bool {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !trimmed.contains(" ")
    }
}

/// Verdict de la vérification d'identité après un login dans l'emplacement privé.
public enum IdentityVerdict: Sendable, Equatable {
    /// Le profil est bien celui du compte.
    case verified(OAuthProfile)
    /// Le navigateur a connecté un autre compte : `claude auth logout` dans l'emplacement privé,
    /// refus, rien n'est gardé.
    case refused(actual: String)
}

public enum IdentityCheck {
    public static func verify(expected: String, profile: OAuthProfile) -> IdentityVerdict {
        EmailIdentity.same(expected, profile.email) ? .verified(profile) : .refused(actual: profile.email)
    }

    /// Message affiché après un refus. `cleared` : `claude auth logout` a confirmé la
    /// déconnexion ; sinon le refus tient, mais le nettoyage reste à refaire.
    public static func refusalMessage(expected: String, actual: String, cleared: Bool) -> String {
        let head = "Refusé : le navigateur a connecté \(actual) au lieu de \(expected). "
        if cleared {
            return head + "L'emplacement privé a été vidé ; changez de compte dans le navigateur puis réessayez."
        }
        return head + "La déconnexion de l'emplacement privé n'a pas été confirmée : rien n'est utilisé, "
            + "elle sera refaite au prochain essai ou au prochain lancement."
    }
}

/// Cache des profils par entrée trousseau : `{service, date de modification}`. Une entrée qui ne
/// change pas n'est pas réinterrogée ; une rotation (nouvelle date) invalide le profil.
public struct ProfileCache: Sendable {
    /// `version` désigne l'identifiant qui a produit le profil : la date de modification de
    /// l'entrée (emplacements de session, P4), ou l'empreinte du jeton qui a servi à la requête
    /// (emplacement privé), pour qu'un profil ne soit jamais rangé sous un autre jeton.
    public struct Key: Hashable, Sendable {
        public var service: String
        public var version: String

        public init(service: String, version: String) {
            self.service = service
            self.version = version
        }

        public init(service: String, modifiedAt: Date) {
            self.init(service: service, version: "mdat:\(modifiedAt.timeIntervalSince1970)")
        }

        /// Clé liée au jeton lui-même, par une empreinte qui ne permet pas de le retrouver.
        public init(service: String, token: String) {
            self.init(service: service, version: "tok:" + ProfileCache.fingerprint(token: token))
        }
    }

    /// 16 premiers hex de sha256(jeton) : distingue deux jetons sans rien révéler de l'un.
    public static func fingerprint(token: String) -> String {
        String(SHA256.hex(Array(token.utf8)).prefix(16))
    }

    private var entries: [String: (version: String, profile: OAuthProfile)] = [:]

    public init() {}

    public func profile(for key: Key) -> OAuthProfile? {
        guard let entry = entries[key.service], entry.version == key.version else { return nil }
        return entry.profile
    }

    public mutating func store(_ profile: OAuthProfile, for key: Key) {
        entries[key.service] = (key.version, profile)
    }

    public mutating func invalidate(service: String) {
        entries[service] = nil
    }
}

/// Compte actif réel : l'emplacement nommé par `~/.claude-usage/active` contient-il bien le compte
/// que son nom annonce ?
public enum ActiveIdentity {
    /// Phrase d'écart, nil quand tout concorde. `expectedEmail` : l'e-mail du compte suivi sous ce
    /// slug, s'il y en a un ; sinon le slug est comparé au slug de l'e-mail trouvé
    /// (`team@example.com` → `team-example-com`).
    public static func mismatch(slug: String, expectedEmail: String?, found: OAuthProfile) -> String? {
        if let expectedEmail, !expectedEmail.isEmpty {
            if EmailIdentity.same(expectedEmail, found.email) { return nil }
            return "L'emplacement actif « \(slug) » contient \(found.email), pas \(expectedEmail)."
        }
        if Slug.make(found.email) == slug { return nil }
        return "L'emplacement actif « \(slug) » contient \(found.email)."
    }
}
