import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Filet d'un an : un jeton `claude setup-token` n'a que le scope `user:inference`. L'usage et le
/// profil lui sont refusés (403), mais un `POST /v1/messages` minimal renvoie les en-têtes
/// `anthropic-ratelimit-unified-*` : session 5 h et semaine, sans détail par modèle ni identité.
public enum YearToken {
    /// Élément de trousseau propre à l'app ; le compte de l'élément est l'e-mail du compte suivi.
    public static let keychainService = "io.github.kodflow.claude-quota-bar.token"

    /// Nettoie un jeton collé : espaces et sauts de ligne retirés ; nil s'il reste vide.
    public static func sanitize(_ pasted: String) -> String? {
        let cleaned = String(pasted.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Décodage des en-têtes `anthropic-ratelimit-unified-{5h,7d}-{utilization,reset}`.
///
/// `utilization` est une fraction (0.02 = 2 %), `reset` un instant en secondes depuis l'epoch.
public enum RateLimitHeaderDecoder {
    public static let prefix = "anthropic-ratelimit-unified-"
    /// Plafond d'un pourcentage accepté (10 000 fois le quota) : au-delà, l'en-tête est ignoré.
    public static let maximumPercent: Double = 1_000_000

    /// Instantané 5 h + semaine, nil si aucune des deux fenêtres n'est présente. Les noms
    /// d'en-têtes sont comparés sans casse.
    public static func decode(headers: [String: String]) -> UsageSnapshot? {
        var lowered: [String: String] = [:]
        for (key, value) in headers { lowered[key.lowercased()] = value.trimmingCharacters(in: .whitespaces) }
        var session = window(lowered, key: "5h", kind: .session, label: "session")
        let weekly = window(lowered, key: "7d", kind: .weekly, label: "weekly")
        // Pas de fenêtre 5 h ouverte (en-têtes 7 j seuls, statut allowed) : session à 0 % sans reset.
        if session == nil, weekly != nil, lowered[prefix + "status"]?.lowercased() == "allowed" {
            session = QuotaWindow(kind: .session, label: "session", percent: 0, resetsAt: nil)
        }
        guard session != nil || weekly != nil else { return nil }
        return UsageSnapshot(session: session, weekly: weekly)
    }

    private static func window(_ headers: [String: String], key: String, kind: QuotaKind, label: String) -> QuotaWindow? {
        guard let raw = headers[prefix + key + "-utilization"], let fraction = Double(raw), fraction.isFinite else { return nil }
        let reset = headers[prefix + key + "-reset"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let percent = (fraction * 100 * 100).rounded() / 100
        // Une valeur que l'interface ne peut pas convertir en entier est rejetée ; un dépassement
        // de 100 % reste valide.
        guard percent.isFinite, percent >= 0, percent <= maximumPercent else { return nil }
        return QuotaWindow(kind: kind, label: label, percent: percent, resetsAt: reset)
    }

    /// En-têtes d'une réponse HTTP, valeurs en texte.
    public static func headers(of response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String { out[key] = "\(value)" }
        }
        return out
    }
}

/// Requête minimale : `max_tokens: 0` (aucun jeton de sortie), Haiku, pour lire les en-têtes de quota.
/// `count_tokens` et `/v1/models` ne renvoient aucun en-tête de quota ; `/api/oauth/usage` refuse ce jeton.
public struct InferenceProbeClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let model = "claude-haiku-5-5"
    public static let anthropicVersion = "2023-06-01"
    public static let system = "You are Claude Code, Anthropic's official CLI for Claude."

    private let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public static func body() -> Data {
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 0,
            "system": system,
            "messages": [["role": "user", "content": "ok"]],
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    }

    public static func request(token: String) -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(UsageClient.betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("QuotaBar/\(QuotaCore.version)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body()
        return request
    }

    /// 5 h et semaine lus dans les en-têtes. Un 429 porte aussi les en-têtes : ils sont lus.
    public func fetch(token: String) async -> Result<UsageSnapshot, UsageFetchError> {
        let response: HTTPURLResponse
        do {
            (_, response) = try await transport.send(Self.request(token: token))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
        let snapshot = RateLimitHeaderDecoder.decode(headers: RateLimitHeaderDecoder.headers(of: response))
        switch response.statusCode {
        case 200..<300:
            return snapshot.map { .success($0) } ?? .failure(.decoding)
        case 429:
            if let snapshot { return .success(snapshot) }
            return .failure(.rateLimited(retryAfter: nil))
        case 401: return .failure(.unauthorized)
        case 403: return .failure(.forbidden)
        default: return .failure(.http(status: response.statusCode))
        }
    }
}

/// Cadence du filet : une requête au plus toutes les 15 min par compte.
public struct FallbackThrottle: Sendable, Equatable {
    public static let minimumInterval: TimeInterval = 15 * 60

    public private(set) var lastProbeAt: [UUID: Date] = [:]

    public init() {}

    public func canProbe(_ id: UUID, now: Date) -> Bool {
        guard let last = lastProbeAt[id] else { return true }
        return now.timeIntervalSince(last) >= Self.minimumInterval
    }

    public mutating func record(_ id: UUID, at now: Date) {
        lastProbeAt[id] = now
    }

    /// Nouveau jeton rangé pour ce compte : il peut être essayé tout de suite. Les autres comptes
    /// gardent leur cadence.
    public mutating func reset(_ id: UUID) {
        lastProbeAt[id] = nil
    }
}
