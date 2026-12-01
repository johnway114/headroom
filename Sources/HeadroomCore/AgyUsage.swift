import Foundation

/// Quota for Google Antigravity, read from the official Antigravity CLI.
///
/// `agy -p "/usage" --output-format json` runs the CLI's own `/usage` command in print
/// mode. The CLI answers it from the account's live quota without starting a model turn,
/// so the call reports `num_turns: 0` and zero tokens: it never spends plan quota. Headroom
/// never reads, copies or sends Antigravity's sign-in tokens; `agy` talks to Google itself.
public enum AgyUsage {
    public static let providerID = "google-antigravity"
    public static let source = "agy /usage"
    static let arguments = ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"]

    // MARK: Decoding

    private struct Output: Decodable {
        var status: String?
        var response: String?
        var command: Command?
    }

    private struct Command: Decodable {
        var name: String?
        var data: CommandData?
    }

    private struct CommandData: Decodable {
        var groups: [Group]?
    }

    private struct Group: Decodable {
        var name: String?
        var buckets: [Bucket]?
    }

    private struct Bucket: Decodable {
        var id: String?
        var window: String?
        var remainingFraction: Double?
        var resetTime: String?
        var disabled: Bool?

        enum CodingKeys: String, CodingKey {
            case id, window, disabled
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }

    /// Builds the Antigravity report from `agy -p "/usage" --output-format json` output.
    ///
    /// One limit per model group and window, with the remaining fraction exactly as the CLI
    /// reports it. Buckets the CLI marks `disabled` (a 5-hour window that does not apply
    /// while the weekly limit is spent) are left out rather than shown as a full bar.
    public static func decodeReport(_ data: Data, fetchedAt: Date) throws -> ProviderReport {
        var payload = data
        if let start = payload.firstIndex(of: UInt8(ascii: "{")) {
            payload = payload.subdata(in: start..<payload.endIndex)
        }
        let output: Output
        do {
            output = try JSONDecoder().decode(Output.self, from: payload)
        } catch {
            throw AgyUsageError.unrecognised("output is not the JSON `agy` normally prints")
        }
        if let status = output.status, status != "SUCCESS" {
            throw AgyUsageError.commandFailed(AgyUsageError.excerpt(output.response ?? status))
        }
        guard output.command?.name == "usage", let groups = output.command?.data?.groups, !groups.isEmpty else {
            throw AgyUsageError.unrecognised("no quota groups in the /usage result")
        }

        var limits: [UsageLimit] = []
        for group in groups {
            let groupName = displayName(group.name)
            for bucket in group.buckets ?? [] {
                if let limit = makeLimit(bucket: bucket, groupName: groupName, fetchedAt: fetchedAt) {
                    limits.append(limit)
                }
            }
        }
        guard !limits.isEmpty else {
            throw AgyUsageError.unrecognised("every quota bucket is disabled or unreadable")
        }

        let exhausted = ProviderReport.visibleLimits(in: limits, provider: providerID).contains(where: \.isExhausted)
        return ProviderReport(
            provider: providerID,
            fetchedAt: fetchedAt.timeIntervalSince1970 * 1000,
            limits: limits,
            metadata: ProviderMetadata(allowed: !exhausted, limitReached: exhausted, source: source)
        )
    }

    /// Report shown instead of numbers when `agy` cannot be read: no limits, a reason.
    public static func unavailableReport(reason: String, fetchedAt: Date) -> ProviderReport {
        ProviderReport(
            provider: providerID,
            fetchedAt: fetchedAt.timeIntervalSince1970 * 1000,
            metadata: ProviderMetadata(source: source),
            unavailableReason: reason
        )
    }

    /// True once a window reported by `report` has reset since the report was taken, so the
    /// numbers on screen describe a window that no longer exists. Headroom then asks `agy`
    /// again instead of guessing the new remaining share.
    public static func needsRefresh(_ report: ProviderReport, now: Date, grace: TimeInterval = 15) -> Bool {
        report.limits.contains { limit in
            guard let reset = limit.resetsAt else { return false }
            return report.fetchedDate < reset && now >= reset.addingTimeInterval(grace)
        }
    }

    // MARK: Limits

    private static func makeLimit(bucket: Bucket, groupName: String, fetchedAt: Date) -> UsageLimit? {
        guard bucket.disabled != true,
              let id = bucket.id, !id.isEmpty,
              let raw = bucket.remainingFraction, raw.isFinite
        else { return nil }
        let remaining = max(0, min(1, raw))
        let used = 1 - remaining
        let (windowID, windowLabel, durationMs) = parseWindow(bucket.window ?? id)
        // Bucket ids are `<pool>-<window>`; `3p` is the Claude and GPT pool.
        let pool = id.lowercased().split(separator: "-").first.map(String.init) ?? id.lowercased()
        let thirdParty = pool == "3p"
        return UsageLimit(
            id: "\(providerID):\(pool):default:\(id)",
            label: "Usage (\(groupName))",
            scope: LimitScope(
                provider: providerID,
                tier: thirdParty ? "third-party" : nil,
                windowId: windowID,
                shared: true
            ),
            window: LimitWindow(
                id: windowID,
                label: windowLabel,
                durationMs: durationMs,
                resetsAt: bucket.resetTime.flatMap(parseDate).map { $0.timeIntervalSince1970 * 1000 }
            ),
            amount: LimitAmount(
                used: used * 100,
                limit: 100,
                remaining: remaining * 100,
                usedFraction: used,
                remainingFraction: remaining,
                unit: "percent"
            ),
            status: remaining <= 0 ? "exhausted" : "ok"
        )
    }

    /// "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude and GPT".
    private static func displayName(_ raw: String?) -> String {
        var name = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for suffix in [" models", " model"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        return name.isEmpty ? "Antigravity" : name
    }

    private static func parseWindow(_ raw: String) -> (String, String, Double?) {
        let suffix = raw.lowercased().split(separator: "-").last.map(String.init) ?? raw.lowercased()
        switch suffix {
        case "5h", "5hr", "5hour":
            return ("5h", "5 Hour", 5 * 3_600_000)
        case "daily", "day", "1d", "24h":
            return ("daily", "Daily", 24 * 3_600_000)
        case "weekly", "week", "7d", "1w":
            return ("weekly", "Weekly", 7 * 24 * 3_600_000)
        case "monthly", "month", "30d":
            return ("monthly", "Monthly", 30 * 24 * 3_600_000)
        default:
            return (suffix, suffix.capitalized, nil)
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed)
    }
}

public enum AgyUsageError: LocalizedError, Sendable, Equatable {
    case notInstalled
    case timedOut(Int)
    case launchFailed(String)
    case exited(Int32, String)
    case commandFailed(String)
    case unrecognised(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            "Antigravity CLI (agy) not found. Expected ~/.local/bin/agy"
        case .timedOut(let seconds):
            "agy /usage did not answer within \(seconds) seconds"
        case .launchFailed(let message):
            "agy could not be started: \(message)"
        case .exited(let code, let message):
            message.isEmpty ? "agy /usage exited with code \(code)" : "agy /usage failed (\(code)): \(message)"
        case .commandFailed(let message):
            "agy /usage reported: \(message)"
        case .unrecognised(let detail):
            "agy /usage output was not recognised (\(detail)); the CLI may have changed"
        }
    }

    /// First useful line of CLI output, short enough for a menu row.
    static func excerpt(_ text: String) -> String {
        let line = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty } ?? ""
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }
}

public enum AgyPath {
    public static func resolve(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        override: URL? = nil
    ) -> URL? {
        if let override, FileManager.default.isExecutableFile(atPath: override.path) {
            return override
        }
        if let stored = UserDefaults.standard.string(forKey: "agyPath"),
           FileManager.default.isExecutableFile(atPath: stored)
        {
            return URL(fileURLWithPath: stored)
        }
        let candidates = [
            home.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return hit
        }
        return ExecutableLookup.loginShell("agy")
    }
}

public enum AgyUsageFetcher {
    /// Default seconds to wait for `agy`; a normal answer takes about three.
    public static let defaultTimeout: TimeInterval = 30

    /// Runs the CLI's `/usage` command and returns its JSON stdout.
    ///
    /// The child gets a minimal environment (no API keys or other secrets inherited from
    /// the app's launch environment), a scratch working directory, and no log file.
    public static func fetchJSON(agy: URL, timeout: TimeInterval = defaultTimeout) throws -> Data {
        let process = Process()
        process.executableURL = agy
        process.arguments = AgyUsage.arguments
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = [
            "HOME": home,
            "USER": NSUserName(),
            "PATH": "\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw AgyUsageError.launchFailed(error.localizedDescription)
        }

        let out = PipeReader(stdout.fileHandleForReading)
        let err = PipeReader(stderr.fileHandleForReading)
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw AgyUsageError.timedOut(Int(timeout))
        }
        let output = out.finish()
        let errorOutput = err.finish()
        guard process.terminationStatus == 0 else {
            let message = String(data: errorOutput, encoding: .utf8).map(AgyUsageError.excerpt)
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? String(data: output, encoding: .utf8).map(AgyUsageError.excerpt) ?? ""
            throw AgyUsageError.exited(process.terminationStatus, message)
        }
        return output
    }
}

/// Drains a pipe on a background queue so a chatty child can never block on a full buffer.
private final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let finished = DispatchGroup()

    init(_ handle: FileHandle) {
        finished.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            let bytes = handle.readDataToEndOfFile()
            lock.lock()
            data = bytes
            lock.unlock()
            finished.leave()
        }
    }

    func finish() -> Data {
        finished.wait()
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
