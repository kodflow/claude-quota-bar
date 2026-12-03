import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Port HTTP : `URLSession` en production, un faux en test.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                }
            }.resume()
        }
    }
}

/// Échec d'une lecture de quota, tel que l'UI l'affiche.
public enum UsageFetchError: Error, Equatable, Sendable {
    /// 401 : jeton expiré ou révoqué.
    case unauthorized
    /// 403 : jeton sans le scope `user:profile` (ex. `claude setup-token`).
    case forbidden
    /// 429 : limitation ; `retryAfter` seulement s'il est présent et strictement positif.
    case rateLimited(retryAfter: TimeInterval?)
    case http(status: Int)
    case decoding
    case transport(String)
}

/// Client de `GET https://api.anthropic.com/api/oauth/usage`.
public struct UsageClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    public static let betaHeader = "oauth-2025-04-20"

    private let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public static func request(token: String) -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("QuotaBar/\(QuotaCore.version)", forHTTPHeaderField: "User-Agent")
        return request
    }

    public func fetch(token: String) async -> Result<UsageSnapshot, UsageFetchError> {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(Self.request(token: token))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
        switch response.statusCode {
        case 200..<300:
            guard let snapshot = try? UsageDecoder.decode(data) else { return .failure(.decoding) }
            return .success(snapshot)
        case 401:
            return .failure(.unauthorized)
        case 403:
            return .failure(.forbidden)
        case 429:
            let header = response.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            return .failure(.rateLimited(retryAfter: header.flatMap { $0 > 0 ? $0 : nil }))
        default:
            return .failure(.http(status: response.statusCode))
        }
    }
}
