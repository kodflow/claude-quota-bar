import Foundation

/// Erreur de décodage : seule une charge qui n'est pas un objet JSON est refusée.
public enum UsageDecodingError: Error, Equatable {
    case notAJSONObject
}

/// Décodeur tolérant de `GET /api/oauth/usage`.
///
/// Le schéma n'est pas publié : chaque champ est optionnel, une clé inconnue est ignorée, un champ
/// d'un type inattendu est traité comme absent au lieu de faire échouer tout le décodage.
/// `limits[]` est la source de vérité indépendante du forfait ; les seaux historiques
/// (`five_hour`, `seven_day`, `seven_day_opus`, `seven_day_sonnet`) ne servent que de repli.
/// Même logique que `status-line/internal/adapter/usage/response.go`.
public enum UsageDecoder {
    public static func decode(_ data: Data) throws -> UsageSnapshot {
        let object = try? JSONSerialization.jsonObject(with: data)
        guard let root = object as? [String: Any] else { throw UsageDecodingError.notAJSONObject }
        return map(root)
    }

    static func map(_ root: [String: Any]) -> UsageSnapshot {
        var snapshot = UsageSnapshot()

        for case let entry as [String: Any] in (root["limits"] as? [Any]) ?? [] {
            // Une entrée sans pourcentage ne porte aucun signal exploitable.
            guard let percent = number(entry["percent"]) else { continue }
            let kind = entry["kind"] as? String
            let group = entry["group"] as? String
            let resetsAt = (entry["resets_at"] as? String).flatMap(RFC3339.parse)
            let active = (entry["is_active"] as? Bool) ?? true

            if group == "session" {
                snapshot.session = QuotaWindow(kind: .session, label: "session", percent: percent, resetsAt: resetsAt, isActive: active)
            } else if kind == "weekly_scoped" {
                let label = scopeLabel(entry["scope"])
                snapshot.scoped.append(QuotaWindow(kind: .scoped, label: label, percent: percent, resetsAt: resetsAt, isActive: active))
            } else if group == "weekly" {
                snapshot.weekly = QuotaWindow(kind: .weekly, label: "weekly", percent: percent, resetsAt: resetsAt, isActive: active)
            }
        }

        if snapshot.session == nil, let bucket = period(root["five_hour"]) {
            snapshot.session = QuotaWindow(kind: .session, label: "session", percent: bucket.percent, resetsAt: bucket.resetsAt)
        }
        if snapshot.weekly == nil {
            let bucket = period(root["seven_day"]) ?? period(root["seven_day_oauth_apps"])
            if let bucket {
                snapshot.weekly = QuotaWindow(kind: .weekly, label: "weekly", percent: bucket.percent, resetsAt: bucket.resetsAt)
            }
        }
        // Seaux hebdo par modèle historiques, seulement quand limits[] n'en a donné aucun.
        if snapshot.scoped.isEmpty {
            for (key, label) in [("seven_day_opus", "opus"), ("seven_day_sonnet", "sonnet")] {
                if let bucket = period(root[key]) {
                    snapshot.scoped.append(QuotaWindow(kind: .scoped, label: label, percent: bucket.percent, resetsAt: bucket.resetsAt))
                }
            }
        }

        snapshot.extra = extraUsage(root["extra_usage"])
        return snapshot
    }

    /// Un seau historique `{utilization, resets_at}` ; nil s'il est null ou sans `utilization`.
    private static func period(_ value: Any?) -> (percent: Double, resetsAt: Date?)? {
        guard let dict = value as? [String: Any], let percent = number(dict["utilization"]) else { return nil }
        return (percent, (dict["resets_at"] as? String).flatMap(RFC3339.parse))
    }

    /// Le solde de crédits, seulement s'il est présent et activé.
    private static func extraUsage(_ value: Any?) -> ExtraUsage? {
        guard let dict = value as? [String: Any], (dict["is_enabled"] as? Bool) == true else { return nil }
        return ExtraUsage(
            percent: number(dict["utilization"]) ?? 0,
            usedMinor: number(dict["used_credits"]) ?? 0,
            limitMinor: number(dict["monthly_limit"]) ?? 0,
            currency: (dict["currency"] as? String) ?? "",
            decimals: number(dict["decimal_places"]).map { Int($0) } ?? 2
        )
    }

    /// Libellé court d'une entrée scopée : nom affiché, sinon identifiant, sinon « model ».
    static func scopeLabel(_ scope: Any?) -> String {
        guard let model = (scope as? [String: Any])?["model"] as? [String: Any] else { return "model" }
        if let name = model["display_name"] as? String, !name.isEmpty { return name.lowercased() }
        if let id = model["id"] as? String, !id.isEmpty { return id.lowercased() }
        return "model"
    }

    /// Lit un nombre JSON quel que soit son type de pont (Double, Int, NSNumber).
    static func number(_ value: Any?) -> Double? {
        switch value {
        case let double as Double:
            return double
        case let int as Int:
            return Double(int)
        case let number as NSNumber:
            return number.doubleValue
        default:
            return nil
        }
    }
}
