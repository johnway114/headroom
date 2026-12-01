import Foundation

public enum ProviderStyle {
    public static func title(_ id: String) -> String {
        switch id {
        case "anthropic": "Anthropic"
        case "openai-codex", "openai": "OpenAI"
        case "google", "google-gemini-cli", "google-antigravity": "Gemini"
        case "github-copilot": "Copilot"
        case "cursor": "Cursor"
        case "openrouter": "OpenRouter"
        default:
            id.split(separator: "-")
                .map { part in
                    part.count <= 3 ? part.uppercased() : part.capitalized
                }
                .joined(separator: " ")
        }
    }

    public static func short(_ id: String) -> String {
        switch id {
        case "anthropic": "A"
        case "openai-codex", "openai": "O"
        case "google", "google-gemini-cli", "google-antigravity": "G"
        case "github-copilot": "P"
        case "cursor": "R"
        default:
            String(title(id).prefix(1)).uppercased()
        }
    }

    public static func aliases(for id: String) -> [String] {
        switch id.lowercased() {
        case "google-antigravity", "google-gemini-cli", "google", "gemini":
            return ["google-antigravity", "google-gemini-cli", "google", "gemini"]
        case "openai-codex", "openai", "codex":
            return ["openai-codex", "openai", "codex"]
        default:
            return [id.lowercased()]
        }
    }
}

public enum Format {
    public static func remainingPercent(_ amount: LimitAmount) -> Int {
        Int((amount.remainingShare * 100).rounded())
    }

    public static func remainingPercent(_ share: Double) -> Int {
        Int((share * 100).rounded())
    }

    public static func age(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 10 { return "just now" }
        if seconds < 60 { return "\(Int(seconds))s ago" }
        if seconds < 3600 {
            return "\(Int(seconds / 60))m ago"
        }
        if seconds < 86_400 {
            let hours = Int(seconds / 3600)
            let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
            return minutes == 0 ? "\(hours)h ago" : "\(hours)h \(minutes)m ago"
        }
        let days = Int(seconds / 86_400)
        return days == 1 ? "1d ago" : "\(days)d ago"
    }

    public static func reset(_ date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "now" }
        if seconds < 60 { return "\(max(1, Int(seconds)))s" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 {
            let hours = Int(seconds / 3600)
            let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
            return minutes == 0 ? "\(hours)h" : "\(hours)h\(minutes)m"
        }
        let days = Int(seconds / 86_400)
        let hours = Int(seconds.truncatingRemainder(dividingBy: 86_400) / 3600)
        return hours == 0 ? "\(days)d" : "\(days)d\(hours)h"
    }

    public static func accountLabel(_ metadata: ProviderMetadata?) -> String? {
        if let email = metadata?.email, !email.isEmpty { return email }
        if let accountId = metadata?.accountId, !accountId.isEmpty { return accountId }
        return nil
    }

    public static func limitGroup(_ limit: UsageLimit) -> String {
        if limit.label.hasPrefix("Usage (") && limit.label.hasSuffix(")") {
            let start = limit.label.index(limit.label.startIndex, offsetBy: 7)
            let end = limit.label.index(before: limit.label.endIndex)
            return String(limit.label[start..<end])
        }
        return limit.label
    }

    public static func limitLabel(_ limit: UsageLimit) -> String {
        if limit.label.hasPrefix("Usage (") && limit.label.hasSuffix(")") {
            let start = limit.label.index(limit.label.startIndex, offsetBy: 7)
            let end = limit.label.index(before: limit.label.endIndex)
            let service = String(limit.label[start..<end])
            if let windowLabel = limit.window?.label, !windowLabel.isEmpty {
                return "\(service) (\(windowLabel))"
            }
            return service
        }
        return limit.label
    }

    /// "just now", "12 min ago", "2 h 5 min ago", "3 d ago": how long ago an on-demand reading was taken.
    public static func readAge(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes) min ago" }
        if minutes < 24 * 60 {
            let hours = minutes / 60
            let rest = minutes % 60
            return rest == 0 ? "\(hours) h ago" : "\(hours) h \(rest) min ago"
        }
        return "\(minutes / (24 * 60)) d ago"
    }

    /// Line shown with an on-demand reading, or nil when the report is not one.
    /// Never reads as current: a reading carries its age, and a stale one says so.
    public static func readingCaption(_ report: ProviderReport, now: Date = Date()) -> String? {
        if report.awaitingRead == true { return "Click refresh to read Gemini usage" }
        guard report.metadata?.source == AgyUsage.source, !report.limits.isEmpty else { return nil }
        let age = "read \(readAge(report.fetchedDate, now: now))"
        return report.stale == true ? "\(age) · out of date, click refresh" : age
    }

    public static func tooltip(for snapshot: UsageSnapshot, now: Date = Date()) -> String {
        snapshot.groupedProviders.map { group in
            let limits: [UsageLimit]
            if let overall = group.overallLimit {
                limits = [overall]
            } else {
                limits = group.reports.flatMap(\.displayLimits)
            }
            var bits = limits.map { limit in
                "\(limitLabel(limit)) \(remainingPercent(limit.amount))%"
            }
            if bits.isEmpty {
                if group.reports.contains(where: { $0.stale == true }) {
                    bits = ["not current"]
                } else if group.reports.contains(where: { $0.awaitingRead == true }) {
                    bits = ["not read yet"]
                } else if group.reports.contains(where: { $0.unavailableReason != nil }) {
                    bits = ["not available"]
                }
            }
            return "\(ProviderStyle.title(group.provider)): \(bits.joined(separator: " · "))"
        }
        .joined(separator: "\n")
    }
}
