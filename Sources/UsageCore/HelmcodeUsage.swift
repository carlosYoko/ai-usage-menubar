import Foundation

public enum HelmcodeError: Error, LocalizedError, Equatable {
    case noSession
    case sessionExpired
    case unexpectedRedirect
    case httpStatus(Int)
    case malformedResponse(String)

    public var errorDescription: String? {
        switch self {
        case .noSession: "Not signed in to Helmcode."
        case .sessionExpired: "Helmcode session expired. Reconnect to continue."
        case .unexpectedRedirect: "Helmcode redirected the quota request; it was blocked. Reconnect if this persists."
        case .httpStatus(let code): "Helmcode quota endpoint returned HTTP \(code)."
        case .malformedResponse(let detail): "Helmcode returned an unsupported quota response (\(detail))."
        }
    }
}

/// Quota figures for one Helmcode model. Units are whatever `unit` says (e.g. `weighted_tokens`).
public struct HelmcodeQuota: Equatable, Sendable {
    public let remainingPercent: Double
    public let used: Double?
    public let remaining: Double
    public let total: Double
    public let packs: Int?

    public init(remainingPercent: Double, used: Double?, remaining: Double, total: Double, packs: Int? = nil) {
        self.remainingPercent = remainingPercent
        self.used = used
        self.remaining = remaining
        self.total = total
        self.packs = packs
    }
}

public enum HelmcodeResetInfo: Equatable, Sendable {
    case none
    /// Inferred: start of the next calendar month (UTC). Not provided by the API.
    case approximateMonthlyReset(Date)
    /// Expiry of the soonest-expiring prepaid pack. Not a reset: the quota does not renew.
    case packExpiry(Date)
}

public struct HelmcodeModelStatus: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let fundedBy: String
    public let unit: String?
    public let quota: HelmcodeQuota
    public let reset: HelmcodeResetInfo

    public init(id: String, name: String, fundedBy: String = "plan", unit: String? = nil,
                quota: HelmcodeQuota, reset: HelmcodeResetInfo = .none) {
        self.id = id
        self.name = name
        self.fundedBy = fundedBy
        self.unit = unit
        self.quota = quota
        self.reset = reset
    }
}

public struct HelmcodeUsageReport: Equatable, Sendable {
    public let tier: String?
    public let periodStart: Date?
    public let models: [HelmcodeModelStatus]
    public let fetchedAt: Date

    public init(tier: String? = nil, periodStart: Date? = nil, models: [HelmcodeModelStatus], fetchedAt: Date = .now) {
        self.tier = tier
        self.periodStart = periodStart
        self.models = models
        self.fetchedAt = fetchedAt
    }

    /// Lowest remaining percentage among the reported models, if any.
    public var lowestRemainingPercent: Double? {
        models.map(\.quota.remainingPercent).min()
    }

    /// Parses `GET https://cloud-api.helmcode.com/api/usage/quota` (private, undocumented).
    ///
    /// Only fields seen in a real response are interpreted. In particular there is no evidence for an explicit
    /// reset/period-end field or for an "unlimited" flag, so neither is read: any such keys are ignored, the
    /// monthly reset is always the estimated start of the next UTC calendar month, and nothing is ever unlimited.
    public static func parse(_ data: Data, now: Date = .now) throws -> HelmcodeUsageReport {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw HelmcodeError.malformedResponse("not a JSON object")
        }
        guard let rawModels = root["models"] as? [Any] else { throw HelmcodeError.malformedResponse("models missing") }
        let tier = root["tier"] as? String
        var periodStart: Date?
        if let raw = root["periodStart"] {
            guard let text = raw as? String, let date = parseDate(text) else { throw HelmcodeError.malformedResponse("periodStart") }
            periodStart = date
        }
        let monthlyReset = HelmcodeResetInfo.approximateMonthlyReset(approximateNextMonth(after: periodStart, now: now))

        var models: [HelmcodeModelStatus] = []
        var seen = Set<String>()
        for case let item as [String: Any] in rawModels {
            if let status = try parseModel(item, monthlyReset: monthlyReset) {
                guard seen.insert(status.id).inserted else { throw HelmcodeError.malformedResponse("duplicate model \(status.id)") }
                models.append(status)
            }
        }
        guard rawModels.allSatisfy({ $0 is [String: Any] }) else { throw HelmcodeError.malformedResponse("model entry") }
        return HelmcodeUsageReport(tier: tier, periodStart: periodStart, models: models, fetchedAt: now)
    }

    private static func parseModel(_ item: [String: Any], monthlyReset: HelmcodeResetInfo) throws -> HelmcodeModelStatus? {
        guard let id = item["model"] as? String, !id.isEmpty else { throw HelmcodeError.malformedResponse("model id") }
        guard let funding = item["fundedBy"] as? String else { throw HelmcodeError.malformedResponse("\(id): fundedBy") }
        let unit = try optionalString(item["unit"], "\(id): unit")

        switch funding {
        case "plan":
            guard let entitled = try optionalBool(item["entitled"], "\(id): entitled") else {
                throw HelmcodeError.malformedResponse("\(id): entitled missing")
            }
            guard entitled else { return nil }
            let cap = try number(item["cap"], "\(id): cap")
            let remaining = try number(item["remaining"], "\(id): remaining")
            let used = try number(item["tokensUsed"], "\(id): tokensUsed")
            guard cap > 0 else { throw HelmcodeError.malformedResponse("\(id): entitled with zero cap") }
            let quota = try makeQuota(remaining: remaining, total: cap, used: used, packs: nil, id: id)
            return HelmcodeModelStatus(id: id, name: id, fundedBy: funding, unit: unit, quota: quota, reset: monthlyReset)
        case "pack":
            guard let pack = item["pack"] as? [String: Any] else { throw HelmcodeError.malformedResponse("\(id): pack missing") }
            let remaining = try number(pack["remainingTokens"], "\(id): remainingTokens")
            let total = try number(pack["totalTokens"], "\(id): totalTokens")
            let packs = try number(pack["packs"], "\(id): packs")
            guard packs == packs.rounded(), packs < Double(Int.max) else { throw HelmcodeError.malformedResponse("\(id): packs") }
            guard total > 0 else { return nil }   // no active pack: nothing to show
            let quota = try makeQuota(remaining: remaining, total: total, used: total - remaining, packs: Int(packs), id: id)
            var reset = HelmcodeResetInfo.none
            if let raw = pack["nextExpiresAt"] {
                guard let text = raw as? String, let date = parseDate(text) else { throw HelmcodeError.malformedResponse("\(id): nextExpiresAt") }
                reset = .packExpiry(date)
            }
            let packUnit = try optionalString(pack["unit"], "\(id): pack unit") ?? unit
            return HelmcodeModelStatus(id: id, name: id, fundedBy: funding, unit: packUnit, quota: quota, reset: reset)
        default:
            throw HelmcodeError.malformedResponse("\(id): unknown fundedBy \(funding)")
        }
    }

    private static func makeQuota(remaining: Double, total: Double, used: Double?, packs: Int?, id: String) throws -> HelmcodeQuota {
        let percent = remaining / total * 100
        guard percent.isFinite, percent >= 0, percent <= 100 else { throw HelmcodeError.malformedResponse("\(id): invalid percent") }
        return HelmcodeQuota(remainingPercent: percent, used: used, remaining: remaining, total: total, packs: packs)
    }

    private static func isBool(_ value: NSNumber) -> Bool { CFGetTypeID(value) == CFBooleanGetTypeID() }

    private static func number(_ raw: Any?, _ field: String) throws -> Double {
        guard let value = raw as? NSNumber, !isBool(value), value.doubleValue.isFinite, value.doubleValue >= 0 else {
            throw HelmcodeError.malformedResponse(field)
        }
        return value.doubleValue
    }

    private static func optionalBool(_ raw: Any?, _ field: String) throws -> Bool? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let value = raw as? NSNumber, isBool(value) else { throw HelmcodeError.malformedResponse(field) }
        return value.boolValue
    }

    private static func optionalString(_ raw: Any?, _ field: String) throws -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let value = raw as? String else { throw HelmcodeError.malformedResponse(field) }
        return value
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func parseDate(_ text: String) -> Date? {
        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian)
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        if let date = day.date(from: text) { return date }
        // Servers emit variable-length fractional seconds; drop them (sub-second precision is irrelevant here).
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: trimmed)
    }

    /// First instant of the calendar month after `base` (UTC); falls forward from `now` if that is already past.
    private static func approximateNextMonth(after base: Date?, now: Date) -> Date {
        func next(_ date: Date) -> Date {
            let start = utc.dateInterval(of: .month, for: date)!.start
            return utc.date(byAdding: .month, value: 1, to: start)!
        }
        let candidate = next(base ?? now)
        return candidate > now ? candidate : next(now)
    }
}
