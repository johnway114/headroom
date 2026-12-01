import Foundation

public struct UsageSnapshot: Codable, Sendable, Hashable {
    public var generatedAt: Double
    public var reports: [ProviderReport]
    public var capacity: [String: [CapacityWindow]]?

    public init(
        generatedAt: Double,
        reports: [ProviderReport],
        capacity: [String: [CapacityWindow]]? = nil
    ) {
        self.generatedAt = generatedAt
        self.reports = reports
        self.capacity = capacity
    }

    public var generatedDate: Date {
        Date(timeIntervalSince1970: generatedAt / 1000)
    }

    public static func decode(_ data: Data) throws -> UsageSnapshot {
        var payload = data
        if let start = payload.firstIndex(of: UInt8(ascii: "{")) {
            payload = payload.subdata(in: start..<payload.endIndex)
        }
        return try JSONDecoder().decode(UsageSnapshot.self, from: payload)
    }
    
    /// Returns a snapshot with reports for the supplied account emails or provider:email identifiers removed.
    /// Matching is case-insensitive and affects display data only; the provider
    /// credential remains authenticated.
    public func excludingEmails(_ emails: Set<String>) -> UsageSnapshot {
        let normalized = Set(
            emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !normalized.isEmpty else { return self }

        var filtered = self
        filtered.reports.removeAll { report in
            guard let email = report.metadata?.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
            if normalized.contains(email) { return true }
            let provider = report.provider.lowercased()
            if normalized.contains("\(provider):\(email)") { return true }
            for alias in ProviderStyle.aliases(for: provider) {
                if normalized.contains("\(alias):\(email)") { return true }
            }
            return false
        }
        return filtered
    }

    /// Merges a supplemental provider report (for example, from Antigravity CLI)
    /// into this snapshot without creating duplicate entries for the same account.
    public func merging(_ supplemental: ProviderReport?) -> UsageSnapshot {
        guard let supplemental else { return self }
        var merged = self
        let targetProvider = supplemental.provider.lowercased()
        let targetEmail = Self.normalizedEmail(supplemental.metadata?.email)

        if let index = merged.reports.firstIndex(where: { existing in
            guard existing.provider.lowercased() == targetProvider else { return false }
            let existingEmail = Self.normalizedEmail(existing.metadata?.email)
            if let targetEmail, let existingEmail {
                return existingEmail == targetEmail
            }
            return targetEmail == nil || existingEmail == nil
        }) {
            if supplemental.fetchedAt >= merged.reports[index].fetchedAt {
                merged.reports[index] = supplemental
            }
        } else {
            merged.reports.append(supplemental)
        }
        return merged
    }

    private static func normalizedEmail(_ email: String?) -> String? {
        guard let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    public var groupedProviders: [ProviderGroup] {
        var order: [String] = []
        var map: [String: [ProviderReport]] = [:]
        for report in reports {
            if Self.isXAI(report.provider) {
                continue
            }
            if map[report.provider] == nil {
                order.append(report.provider)
            }
            map[report.provider, default: []].append(report)
        }
        return order
            .compactMap { id -> ProviderGroup? in
                guard let reports = map[id] else { return nil }
                return ProviderGroup(provider: id, reports: reports)
            }
            .sorted { $0.minRemaining < $1.minRemaining }
    }

    public var tightest: (ProviderReport, UsageLimit)? {
        groupedProviders
            .flatMap { group in group.reports.flatMap { report in report.displayLimits.map { (report, $0) } } }
            .min { lhs, rhs in
                lhs.1.remainingShare < rhs.1.remainingShare
            }
    }

    private static func isXAI(_ provider: String) -> Bool {
        let p = provider.lowercased()
        return p == "xai-oauth" || p == "xai"
    }
}

public struct ProviderGroup: Sendable, Hashable, Identifiable {
    public var id: String { provider }
    public var provider: String
    public var reports: [ProviderReport]

    public var minRemaining: Double {
        reports.flatMap(\.displayLimits).map(\.remainingShare).min() ?? 1
    }

    public var showsAccountLabels: Bool {
        reports.count > 1
    }

    /// Providers that surface a single "Overall" summary row: one number for
    /// the tightest binding window across every account, reset time included.
    private static let overallSummaryProviders: Set<String> = ["opencode-go"]

    public var overallLimit: UsageLimit? {
        guard Self.overallSummaryProviders.contains(provider) else { return nil }
        guard let binding = reports.flatMap(\.displayLimits)
            .min(by: { $0.remainingShare < $1.remainingShare })
        else { return nil }
        return UsageLimit(
            id: "\(provider):overall",
            label: "Overall",
            window: binding.window,
            amount: binding.amount,
            status: binding.status
        )
    }
}

public struct ProviderReport: Codable, Sendable, Hashable, Identifiable {
    public var provider: String
    public var fetchedAt: Double
    public var limits: [UsageLimit]
    public var resetCredits: ResetCredits?
    public var metadata: ProviderMetadata?
    /// Set when the source could not be read. With no limits the popover shows
    /// "Not available" and this reason; with a previous reading it shows the reason above it.
    public var unavailableReason: String?
    /// True for an on-demand reading (Antigravity) that is too old, or describes a window
    /// that has since reset. Shown with its age but never treated as current.
    public var stale: Bool?
    /// True for the placeholder shown before the first on-demand reading.
    public var awaitingRead: Bool?

    public var id: String {
        let account = metadata?.accountId ?? metadata?.email ?? ""
        return "\(provider):\(account):\(fetchedAt)"
    }

    public var fetchedDate: Date {
        Date(timeIntervalSince1970: fetchedAt / 1000)
    }

    public init(
        provider: String,
        fetchedAt: Double,
        limits: [UsageLimit] = [],
        resetCredits: ResetCredits? = nil,
        metadata: ProviderMetadata? = nil,
        unavailableReason: String? = nil
    ) {
        self.provider = provider
        self.fetchedAt = fetchedAt
        self.limits = limits
        self.resetCredits = resetCredits
        self.metadata = metadata
        self.unavailableReason = unavailableReason
    }

    /// Limits that drive the menu bar mark, ordering, tooltip and Calendar reset events.
    /// A stale on-demand reading (see `stale`) contributes none: it is not current.
    public var displayLimits: [UsageLimit] {
        if stale == true { return [] }
        return Self.sorted(Self.visibleLimits(in: limits, provider: provider))
    }

    /// Limits the popover lists. Equal to `displayLimits`, except that a stale on-demand
    /// Antigravity reading is still listed (dimmed, with its age) instead of vanishing.
    public var popoverLimits: [UsageLimit] {
        guard provider == "google-antigravity" else { return displayLimits }
        return Self.sorted(Self.visibleLimits(in: limits, provider: provider))
    }

    private static func sorted(_ limits: [UsageLimit]) -> [UsageLimit] {
        limits.sorted { lhs, rhs in
            let lhsGroup = Format.limitGroup(lhs)
            let rhsGroup = Format.limitGroup(rhs)
            if lhsGroup != rhsGroup {
                if isLeadGroup(lhsGroup) { return true }
                if isLeadGroup(rhsGroup) { return false }
                return lhsGroup < rhsGroup
            }
            let lhsDuration = lhs.window?.durationMs ?? Double.greatestFiniteMagnitude
            let rhsDuration = rhs.window?.durationMs ?? Double.greatestFiniteMagnitude
            if lhsDuration != rhsDuration {
                return lhsDuration < rhsDuration
            }
            return lhs.id < rhs.id
        }
    }

    private static func isLeadGroup(_ group: String) -> Bool {
        group == "Google" || group == "Gemini"
    }

    /// Visible limits: excludes third-party Antigravity windows and Anthropic Fable tiers.
    static func visibleLimits(
        in limits: [UsageLimit],
        provider: String
    ) -> [UsageLimit] {
        if provider == "google-antigravity" {
            return limits.filter { !Self.isAntigravityThirdParty($0) }
        }
        if provider == "anthropic" {
            return limits.filter { !Self.isFableLimit($0) }
        }
        return limits
    }

    private static func isFableLimit(_ limit: UsageLimit) -> Bool {
        if limit.id == "anthropic:7d:fable" { return true }
        if limit.scope?.tier?.lowercased() == "fable" { return true }
        if limit.label.localizedCaseInsensitiveContains("fable") { return true }
        return false
    }

    private static func isAntigravityThirdParty(_ limit: UsageLimit) -> Bool {
        let parts = limit.id.split(separator: ":")
        guard parts.count >= 2 else { return false }
        switch parts[1].lowercased() {
        case "anthropic", "openai", "3p": return true
        default: return false
        }
    }
}

public struct UsageLimit: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var scope: LimitScope?
    public var window: LimitWindow?
    public var amount: LimitAmount
    public var status: String

    public var remainingShare: Double {
        amount.remainingShare
    }

    public var isExhausted: Bool {
        status == "exhausted" || remainingShare <= 0
    }

    public var resetsAt: Date? {
        window?.resetsDate
    }
    public init(
        id: String,
        label: String,
        scope: LimitScope? = nil,
        window: LimitWindow? = nil,
        amount: LimitAmount,
        status: String
    ) {
        self.id = id
        self.label = label
        self.scope = scope
        self.window = window
        self.amount = amount
        self.status = status
    }
}


public struct LimitScope: Codable, Sendable, Hashable {
    public var provider: String?
    public var accountId: String?
    public var tier: String?
    public var modelId: String?
    public var windowId: String?
    public var shared: Bool?
}

public struct LimitWindow: Codable, Sendable, Hashable {
    public var id: String?
    public var label: String?
    public var durationMs: Double?
    public var resetsAt: Double?

    public var resetsDate: Date? {
        resetsAt.map { Date(timeIntervalSince1970: $0 / 1000) }
    }
    public init(
        id: String? = nil,
        label: String? = nil,
        durationMs: Double? = nil,
        resetsAt: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.durationMs = durationMs
        self.resetsAt = resetsAt
    }
}


public struct LimitAmount: Codable, Sendable, Hashable {
    public var used: Double?
    public var limit: Double?
    public var remaining: Double?
    public var usedFraction: Double?
    public var remainingFraction: Double?
    public var unit: String?

    public init(
        used: Double? = nil,
        limit: Double? = nil,
        remaining: Double? = nil,
        usedFraction: Double? = nil,
        remainingFraction: Double? = nil,
        unit: String? = nil
    ) {
        self.used = used
        self.limit = limit
        self.remaining = remaining
        self.usedFraction = usedFraction
        self.remainingFraction = remainingFraction
        self.unit = unit
    }

    public var remainingShare: Double {
        if let remainingFraction {
            return remainingFraction
        }
        if let remaining, let limit, limit > 0 {
            return remaining / limit
        }
        if let usedFraction {
            return max(0, 1 - usedFraction)
        }
        return 1
    }
}

public struct ResetCredits: Codable, Sendable, Hashable {
    public var availableCount: Int?
    public var credits: [ResetCredit]?
}

public struct ResetCredit: Codable, Sendable, Hashable {
    public var grantedAt: String?
    public var expiresAt: String?
    public var status: String?
}

public struct ProviderMetadata: Codable, Sendable, Hashable {
    public var planType: String?
    public var allowed: Bool?
    public var limitReached: Bool?
    public var email: String?
    public var accountId: String?
    public var orgId: String?
    public var orgName: String?
    public var endpoint: String?
    public var source: String?
    public var billingKind: String?
}

public struct CapacityWindow: Codable, Sendable, Hashable {
    public var window: String
    public var durationMs: Double?
    public var accounts: Double?
    public var usedAccounts: Double?
    public var remainingAccounts: Double?
}
