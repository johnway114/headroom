import Darwin
import Foundation
import HeadroomCore
import Observation
import ServiceManagement

@MainActor
@Observable
final class UsageStore {
    var snapshot: UsageSnapshot?
    var error: String?
    var isRefreshing = false
    var lastAttempt: Date?
    var clock = Date()

    private(set) var calendarError: String?
    private let calendarSync = CalendarResetSync()
    private var lastCalendarPlan: CalendarResetPlan?

    private func syncCalendar(onlyIfChanged: Bool = false) {
        guard isBundled, let snapshot else { return }
        let plan = CalendarResetPlan(snapshot: snapshot)
        if onlyIfChanged, plan == lastCalendarPlan {
            return
        }
        do {
            try calendarSync.sync(plan)
            lastCalendarPlan = plan
            calendarError = nil
        } catch {
            calendarError = error.localizedDescription
        }
    }

    var isBundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private let cacheURL: URL
    private let agyReadingURL: URL
    private let ompOverride: URL?
    private let agyOverride: URL?
    private var baseSnapshot: UsageSnapshot?
    /// Last Gemini reading from `agy`; nil until the owner has asked for one.
    private var antigravityReading: ProviderReport?
    private var lastGeminiAttempt: Date?
    private(set) var isReadingGemini = false
    private static let readGeminiOnOpenKey = "readGeminiOnOpen"

    /// Off by default: read Gemini when the popover opens and the reading is older than 15 minutes.
    var readGeminiOnOpen: Bool = UserDefaults.standard.bool(forKey: "readGeminiOnOpen") {
        didSet { UserDefaults.standard.set(readGeminiOnOpen, forKey: Self.readGeminiOnOpenKey) }
    }
    private static let stayAwakeKey = "stayAwake"
    private static let hiddenUsageEmailsKey = "hiddenUsageEmails"
    private var hiddenUsageEmails: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.hiddenUsageEmailsKey) ?? [])
    }

    private var caffeinateProcess: Process?

    var stayAwake: Bool {
        get { UserDefaults.standard.bool(forKey: Self.stayAwakeKey) }
        set {
            if newValue {
                do {
                    try startCaffeinate()
                    UserDefaults.standard.set(true, forKey: Self.stayAwakeKey)
                } catch {
                    UserDefaults.standard.set(false, forKey: Self.stayAwakeKey)
                    self.error = error.localizedDescription
                }
            } else {
                stopCaffeinate()
                UserDefaults.standard.set(false, forKey: Self.stayAwakeKey)
            }
        }
    }

    private func startCaffeinate() throws {
        guard caffeinateProcess?.isRunning != true else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-s", "-w", "\(ProcessInfo.processInfo.processIdentifier)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        caffeinateProcess = process
    }

    func stopCaffeinate() {
        caffeinateProcess?.terminate()
        caffeinateProcess = nil
    }

    init(
        cacheURL: URL? = nil,
        ompOverride: URL? = nil,
        agyOverride: URL? = nil
    ) {
        self.ompOverride = ompOverride
        self.agyOverride = agyOverride
        let resolvedCacheURL: URL
        if let cacheURL {
            resolvedCacheURL = cacheURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("com.johnconway.headroom", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            resolvedCacheURL = dir.appendingPathComponent("last.json")
        }
        self.cacheURL = resolvedCacheURL
        self.agyReadingURL = resolvedCacheURL.deletingLastPathComponent()
            .appendingPathComponent("gemini-reading.json")
        loadCache()
        if UserDefaults.standard.bool(forKey: Self.stayAwakeKey) {
            do {
                try startCaffeinate()
            } catch {
                UserDefaults.standard.set(false, forKey: Self.stayAwakeKey)
                self.error = error.localizedDescription
            }
        }
    }

    func start() async {
        if isBundled {
            do {
                try await calendarSync.requestAccess()
            } catch {
                calendarError = error.localizedDescription
            }
        }
        await refresh(force: false)
    }

    /// Refreshes the providers that Headroom polls (omp). It never runs `agy`: Gemini is
    /// read only when the owner asks, through `readGemini()`.
    func refresh(force: Bool) async {
        if isRefreshing { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastAttempt = Date()
            clock = Date()
        }
        var ompFailure: Error?
        var ompMissing = false
        if let omp = OmpPath.resolve(override: ompOverride) {
            do {
                let data = try await Task.detached {
                    try UsageFetcher.fetchJSON(omp: omp, invalidate: force)
                }.value
                baseSnapshot = try UsageSnapshot.decode(data)
                try? data.write(to: cacheURL, options: .atomic)
            } catch {
                ompFailure = error
            }
        } else {
            ompFailure = UsageError.ompMissing
            ompMissing = true
        }
        rebuildSnapshot(now: Date())
        error = ompFailure?.localizedDescription
        if ompFailure == nil || (ompMissing && snapshot != nil) {
            syncCalendar(onlyIfChanged: false)
        } else {
            // omp failed, so its windows are stale; only publish what changed.
            syncCalendar(onlyIfChanged: true)
        }
    }

    /// The refresh button: omp and Gemini together. This and `popoverOpened()` are the only
    /// paths that start `agy`.
    func refreshAll() async {
        async let gemini: Void = readGemini()
        await refresh(force: true)
        await gemini
    }

    /// Opening the popover reads Gemini only if the owner turned that on and the reading is
    /// missing or older than 15 minutes.
    func popoverOpened() {
        guard readGeminiOnOpen,
              AgyUsage.isDueOnOpen(antigravityReading, lastAttempt: lastGeminiAttempt, now: Date())
        else { return }
        Task { await readGemini() }
    }

    /// Reads Gemini usage through the official CLI, once, on request. A failure keeps the
    /// previous reading (with its age) under the reason, or shows "Not available" if there
    /// is none; it never turns into a number.
    func readGemini() async {
        if isReadingGemini { return }
        isReadingGemini = true
        lastGeminiAttempt = Date()
        defer {
            isReadingGemini = false
            clock = Date()
        }
        let override = agyOverride
        let result = await Task.detached { () -> Result<ProviderReport, Error> in
            Result {
                guard let agy = AgyPath.resolve(override: override) else {
                    throw AgyUsageError.notInstalled
                }
                let data = try AgyUsageFetcher.fetchJSON(agy: agy)
                return try AgyUsage.decodeReport(data, fetchedAt: Date())
            }
        }.value
        switch result {
        case .success(let report):
            antigravityReading = report
            AgyUsage.saveReading(report, to: agyReadingURL)
        case .failure(let failure):
            antigravityReading = AgyUsage.failedReport(
                reason: failure.localizedDescription,
                previous: antigravityReading,
                failedAt: Date()
            )
        }
        if rebuildSnapshot(now: Date()) {
            syncCalendar(onlyIfChanged: true)
        }
    }

    /// Every 30 seconds: advance the clock and re-judge whether the Gemini reading is still
    /// current. Local only; nothing is fetched.
    func tick() {
        let now = Date()
        clock = now
        if rebuildSnapshot(now: now) {
            syncCalendar(onlyIfChanged: true)
        }
    }

    private func loadCache() {
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? UsageSnapshot.decode(data)
        {
            baseSnapshot = cached
        }
        antigravityReading = AgyUsage.loadReading(from: agyReadingURL)
        rebuildSnapshot(now: Date())
    }

    @discardableResult
    private func rebuildSnapshot(now: Date) -> Bool {
        let gemini = AgyUsage.presenting(antigravityReading ?? AgyUsage.awaitingReadReport(), now: now)
        let merged: UsageSnapshot
        if let baseSnapshot {
            merged = baseSnapshot.merging(gemini).excludingEmails(hiddenUsageEmails)
        } else {
            merged = UsageSnapshot(generatedAt: gemini.fetchedAt, reports: [gemini])
                .excludingEmails(hiddenUsageEmails)
        }
        let changed = merged != snapshot
        snapshot = merged
        return changed
    }
}
