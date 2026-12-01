import Foundation

public struct AntigravityStatusPayload: Codable, Sendable, Hashable {
    public var email: String?
    public var planTier: String?
    public var product: String?
    public var version: String?
    public var quota: [String: AntigravityQuotaBucket]?

    enum CodingKeys: String, CodingKey {
        case email
        case planTier = "plan_tier"
        case product
        case version
        case quota
    }
}

public struct AntigravityQuotaBucket: Codable, Sendable, Hashable {
    public var remainingFraction: Double?
    public var remainingAmount: Double?
    public var resetTime: String?
    public var resetInSeconds: Double?
    public var disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case remainingFraction = "remaining_fraction"
        case remainingAmount = "remaining_amount"
        case resetTime = "reset_time"
        case resetInSeconds = "reset_in_seconds"
        case disabled
    }
}

public enum AntigravityUsage {
    public static let providerID = "google-antigravity"
    public static let cacheFileName = "antigravity.json"
    private static let resetRolloverGraceSeconds: TimeInterval = 60

    public static func defaultCacheURL(
        cachesDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    ) -> URL {
        let base = cachesDirectory ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("com.johnconway.headroom", isDirectory: true)
            .appendingPathComponent(cacheFileName)
    }

    public static func loadReport(from url: URL, now: Date = Date()) -> ProviderReport? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return nil
        }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let fetchedAt = values?.contentModificationDate ?? now
        return try? decodeReport(data, fetchedAt: fetchedAt, now: now)
    }

    public static func decodeReport(
        _ data: Data,
        fetchedAt: Date,
        now: Date = Date()
    ) throws -> ProviderReport? {
        var payloadData = data
        if let start = payloadData.firstIndex(of: UInt8(ascii: "{")) {
            payloadData = payloadData.subdata(in: start..<payloadData.endIndex)
        }
        let payload = try JSONDecoder().decode(AntigravityStatusPayload.self, from: payloadData)
        guard let quota = payload.quota, !quota.isEmpty else {
            return nil
        }

        let email = payload.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEmail = (email?.isEmpty == false) ? email : nil

        let limits = quota.keys.sorted().compactMap { key -> UsageLimit? in
            guard let bucket = quota[key] else { return nil }
            return makeLimit(
                key: key,
                bucket: bucket,
                email: normalizedEmail,
                fetchedAt: fetchedAt,
                now: now
            )
        }
        guard !limits.isEmpty else { return nil }

        let visibleExhausted = ProviderReport.visibleLimits(in: limits, provider: providerID)
            .contains(where: \.isExhausted)
        let metadata = ProviderMetadata(
            planType: payload.planTier,
            allowed: !visibleExhausted,
            limitReached: visibleExhausted,
            email: normalizedEmail,
            accountId: normalizedEmail,
            source: "antigravity-cli"
        )
        return ProviderReport(
            provider: providerID,
            fetchedAt: fetchedAt.timeIntervalSince1970 * 1000,
            limits: limits,
            metadata: metadata
        )
    }

    private static func makeLimit(
        key: String,
        bucket: AntigravityQuotaBucket,
        email: String?,
        fetchedAt: Date,
        now: Date
    ) -> UsageLimit? {
        if bucket.disabled == true { return nil }
        guard let rawFraction = bucket.remainingFraction, rawFraction.isFinite else {
            return nil
        }
        let clamped = max(0, min(1, rawFraction))
        let parsed = parseBucketKey(key)
        let resetDate = resolveResetDate(bucket: bucket, fetchedAt: fetchedAt)
        let rolledOver: Bool = if let resetDate {
            fetchedAt < resetDate && now >= resetDate.addingTimeInterval(resetRolloverGraceSeconds)
        } else {
            false
        }

        let effectiveFraction = rolledOver ? 1.0 : clamped
        let effectiveResetMs: Double? = rolledOver ? nil : resetDate.map { $0.timeIntervalSince1970 * 1000 }
        let usedFraction = max(0, 1 - effectiveFraction)

        let window = LimitWindow(
            id: parsed.windowID,
            label: parsed.windowLabel,
            durationMs: parsed.durationMs,
            resetsAt: effectiveResetMs
        )
        let scope = LimitScope(
            provider: providerID,
            accountId: email,
            windowId: parsed.windowID,
            shared: true
        )
        let amount = LimitAmount(
            used: usedFraction * 100,
            limit: 100,
            remaining: effectiveFraction * 100,
            usedFraction: usedFraction,
            remainingFraction: effectiveFraction,
            unit: "percent"
        )
        return UsageLimit(
            id: "\(providerID):\(parsed.service):default:\(key)",
            label: parsed.label,
            scope: scope,
            window: window,
            amount: amount,
            status: effectiveFraction <= 0 ? "exhausted" : "ok"
        )
    }

    private struct ParsedBucket {
        let service: String
        let label: String
        let windowID: String
        let windowLabel: String
        let durationMs: Double?
    }

    private static func parseBucketKey(_ rawKey: String) -> ParsedBucket {
        let lower = rawKey.lowercased()
        let parts = lower.split { $0 == "-" || $0 == "_" }.map(String.init)
        let prefix = parts.first ?? lower
        let suffix = parts.count > 1 ? parts.dropFirst().joined(separator: "-") : lower

        let service: String
        let label: String
        switch prefix {
        case "3p":
            service = "3p"
            label = "Usage (Third-Party)"
        case "anthropic", "claude":
            service = "anthropic"
            label = "Usage (Anthropic)"
        case "openai", "gpt":
            service = "openai"
            label = "Usage (OpenAI)"
        default:
            service = "google"
            label = "Usage (Google)"
        }

        let (windowID, windowLabel, durationMs) = parseWindow(suffix)
        return ParsedBucket(
            service: service,
            label: label,
            windowID: windowID,
            windowLabel: windowLabel,
            durationMs: durationMs
        )
    }

    private static func parseWindow(_ suffix: String) -> (String, String, Double?) {
        switch suffix {
        case "5h", "5hr", "5hour", "5-hour":
            return ("5h", "5 Hour", 5 * 60 * 60 * 1000)
        case "daily", "day", "1d", "24h":
            return ("daily", "Daily", 24 * 60 * 60 * 1000)
        case "weekly", "week", "7d", "1w":
            return ("weekly", "Weekly", 7 * 24 * 60 * 60 * 1000)
        case "monthly", "month", "30d", "1m":
            return ("monthly", "Monthly", 30 * 24 * 60 * 60 * 1000)
        default:
            let title = suffix
                .split(separator: "-")
                .map { $0.capitalized }
                .joined(separator: " ")
            return (suffix, title.isEmpty ? "Quota" : title, nil)
        }
    }

    private static func resolveResetDate(bucket: AntigravityQuotaBucket, fetchedAt: Date) -> Date? {
        if let raw = bucket.resetTime?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let date = parseISO8601(raw) {
                return date
            }
        }
        if let seconds = bucket.resetInSeconds, seconds.isFinite, seconds > 0 {
            return fetchedAt.addingTimeInterval(seconds)
        }
        return nil
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let withFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? withFractional.parse(value) {
            return date
        }
        let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        return try? standard.parse(value)
    }
}
