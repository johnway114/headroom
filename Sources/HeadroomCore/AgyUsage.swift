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

    // MARK: Automatic polling & freshness
    //
    // Headroom refreshes Gemini alongside omp (at launch, every 15 minutes, when the
    // popover opens, on manual refresh, and when a reported window resets). Between polls
    // the last reading stays cached; if a fetch fails or the Mac wakes after a gap, an
    // expired reading stays visible (dimmed) without driving the menu bar or Calendar.

    /// How long a reading counts as current (15-minute poll interval plus a 5-minute margin
    /// so macOS timer coalescing never flashes a healthy reading as stale).
    public static let currentFor: TimeInterval = 20 * 60

    /// Minimum gap between automatic window-reset retries so a failing CLI never loops.
    public static let resetRetryCooldown: TimeInterval = 60

    /// What to show after a failed read: the reason, over the previous reading when there is one.
    public static func failedReport(reason: String, previous: ProviderReport?, failedAt: Date) -> ProviderReport {
        if var previous, !previous.limits.isEmpty {
            previous.unavailableReason = reason
            return previous
        }
        return unavailableReport(reason: reason, fetchedAt: failedAt)
    }

    /// Report with no limits and a reason: shown as "Not available", never as a number.
    public static func unavailableReport(reason: String, fetchedAt: Date) -> ProviderReport {
        ProviderReport(
            provider: providerID,
            fetchedAt: fetchedAt.timeIntervalSince1970 * 1000,
            metadata: ProviderMetadata(source: source),
            unavailableReason: reason
        )
    }

    /// A reading is stale once it is older than `currentFor`, or once any window it reports
    /// has reset (its numbers then describe a window that no longer exists).
    public static func isStale(_ report: ProviderReport, now: Date) -> Bool {
        guard !report.limits.isEmpty else { return false }
        if now.timeIntervalSince(report.fetchedDate) > currentFor { return true }
        return hasElapsedWindow(report, now: now)
    }

    /// True once any reported window's reset time has passed.
    public static func hasElapsedWindow(_ report: ProviderReport, now: Date) -> Bool {
        report.limits.contains { limit in
            guard let reset = limit.resetsAt else { return false }
            return reset <= now
        }
    }

    /// Whether the 30-second tick should re-read `agy` because a reported window just reset.
    public static func needsResetRefresh(_ report: ProviderReport?, lastAttempt: Date?, now: Date) -> Bool {
        guard let report, !report.limits.isEmpty, hasElapsedWindow(report, now: now) else {
            return false
        }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < resetRetryCooldown {
            return false
        }
        return true
    }

    /// The report as it should be displayed at `now`, flagged stale when it is not current.
    public static func presenting(_ report: ProviderReport, now: Date) -> ProviderReport {
        var shown = report
        shown.stale = isStale(report, now: now) ? true : nil
        return shown
    }

    /// Headroom's own copy of the last good reading (quota numbers only), so a relaunch
    /// still shows it with its age.
    public static func saveReading(_ report: ProviderReport, to url: URL) {
        guard !report.limits.isEmpty, report.unavailableReason == nil else { return }
        var stored = report
        stored.stale = nil
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func loadReading(from url: URL) -> ProviderReport? {
        guard let data = try? Data(contentsOf: url),
              let report = try? JSONDecoder().decode(ProviderReport.self, from: data),
              report.provider == providerID, !report.limits.isEmpty
        else { return nil }
        return report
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
        // Bucket ids are `<pool>-<window>`. `3p` is the Claude and GPT pool, which Headroom
        // does not show: only the Gemini pool is read.
        let pool = id.lowercased().split(separator: "-").first.map(String.init) ?? id.lowercased()
        guard pool != "3p" else { return nil }
        return UsageLimit(
            id: "\(providerID):\(pool):default:\(id)",
            label: "Usage (\(groupName))",
            scope: LimitScope(
                provider: providerID,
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
