import Foundation

public struct CalendarResetEntry: Sendable, Equatable {
    public let key: String
    public let title: String
    public let date: Date
}

/// Excluded windows remove their calendar entries regardless of fetch status.
/// Otherwise only successful windows replace/remove entries; missing/failed windows retain them.
public struct CalendarResetPlan: Sendable, Equatable {
    public let entries: [CalendarResetEntry]
    public let removedKeys: Set<String>

    public init(snapshot: UsageSnapshot, now: Date = Date()) {
        var entries: [CalendarResetEntry] = []
        var removed: Set<String> = []
        var seen: Set<String> = []
        for group in snapshot.groupedProviders {
            for report in group.reports {
                for limit in report.displayLimits {
                    let account = report.metadata?.accountId ?? report.metadata?.email
                        ?? limit.scope?.accountId ?? ""
                    // Length-delimited components avoid ambiguous provider/account/limit boundaries.
                    let key = [report.provider, account, limit.id]
                        .map { "\($0.utf8.count):\($0)" }.joined()
                        .data(using: .utf8)!.base64EncodedString()
                    guard seen.insert(key).inserted else { continue }
                    if Self.isExcluded(provider: report.provider, limit: limit) {
                        removed.insert(key)
                        continue
                    }
                    guard limit.status == "ok" || limit.status == "exhausted" else { continue }
                    guard let date = limit.resetsAt else {
                        removed.insert(key)
                        continue
                    }
                    guard date.timeIntervalSince1970.isFinite else { continue }
                    guard date > now else {
                        removed.insert(key)
                        continue
                    }
                    let provider = report.provider == "openai-codex" ? "Codex" : ProviderStyle.title(report.provider)
                    let accountLabel = report.metadata?.email ?? report.metadata?.accountId ?? limit.scope?.accountId
                    let suffix = accountLabel.map { " (\($0))" } ?? ""
                    entries.append(CalendarResetEntry(
                        key: key,
                        title: "\(provider) — \(Format.limitLabel(limit)) resets\(suffix)",
                        date: date
                    ))
                }
            }
        }
        self.entries = entries
        self.removedKeys = removed
    }

    private static func isExcluded(provider: String, limit: UsageLimit) -> Bool {
        if provider.lowercased().hasPrefix("opencode") { return true }
        if limit.window?.durationMs == 5 * 60 * 60 * 1000 { return true }
        let identifiers = [
            limit.id, limit.label, limit.window?.id, limit.window?.label,
            limit.scope?.windowId, limit.scope?.tier, limit.scope?.modelId
        ].compactMap { $0?.lowercased() }
        for identifier in identifiers {
            if identifier.contains("fable") || identifier.contains("api") || identifier.contains("extra") { return true }
            let tokens = identifier.split { !$0.isLetter && !$0.isNumber }
            if tokens.contains("5h") { return true }
            if identifier.contains("5 hour") || identifier.contains("5-hour")
                || identifier.contains("five-hour") || identifier.contains("five hour") {
                return true
            }
        }
        return false
    }
}
