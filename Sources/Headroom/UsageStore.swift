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
    private let ompOverride: URL?
    private let agyOverride: URL?
    private var baseSnapshot: UsageSnapshot?
    private var antigravityReport: ProviderReport?
    private var isRefreshingAntigravity = false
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

    func refresh(force: Bool) async {
        if isRefreshing { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastAttempt = Date()
            clock = Date()
        }
        // Antigravity (`agy /usage`) and omp are independent sources: fetch them
        // together and let a failure in one leave the other's rows alone.
        async let antigravity = Self.fetchAntigravity(override: agyOverride)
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
        antigravityReport = await antigravity
        rebuildSnapshot(now: Date())
        error = ompFailure?.localizedDescription
        if ompFailure == nil || (ompMissing && snapshot != nil) {
            syncCalendar(onlyIfChanged: false)
        } else {
            // omp failed, so its windows are stale; only publish what changed.
            syncCalendar(onlyIfChanged: true)
        }
    }

    func tick() {
        let now = Date()
        clock = now
        // A window that reset since the last `agy /usage` read is shown stale until the
        // next 15-minute refresh; ask `agy` again once instead of guessing the new share.
        if !isRefreshing, !isRefreshingAntigravity, let report = antigravityReport,
           AgyUsage.needsRefresh(report, now: now)
        {
            isRefreshingAntigravity = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isRefreshingAntigravity = false }
                self.antigravityReport = await Self.fetchAntigravity(override: self.agyOverride)
                if self.rebuildSnapshot(now: Date()) {
                    self.syncCalendar(onlyIfChanged: true)
                }
            }
        }
    }

    /// Reads Antigravity quota through the official CLI. Never throws: any failure becomes a
    /// "Not available" report carrying the reason, so the menu never shows an unverified number.
    private static func fetchAntigravity(override: URL?) async -> ProviderReport {
        await Task.detached {
            do {
                guard let agy = AgyPath.resolve(override: override) else {
                    throw AgyUsageError.notInstalled
                }
                let data = try AgyUsageFetcher.fetchJSON(agy: agy)
                return try AgyUsage.decodeReport(data, fetchedAt: Date())
            } catch {
                return AgyUsage.unavailableReport(reason: error.localizedDescription, fetchedAt: Date())
            }
        }.value
    }

    private func loadCache() {
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? UsageSnapshot.decode(data)
        {
            baseSnapshot = cached
        }
        rebuildSnapshot(now: Date())
    }

    @discardableResult
    private func rebuildSnapshot(now: Date) -> Bool {
        let merged: UsageSnapshot?
        if let baseSnapshot {
            merged = baseSnapshot.merging(antigravityReport).excludingEmails(hiddenUsageEmails)
        } else if let antigravityReport {
            merged = UsageSnapshot(
                generatedAt: antigravityReport.fetchedAt,
                reports: [antigravityReport]
            ).excludingEmails(hiddenUsageEmails)
        } else {
            merged = nil
        }
        let changed = merged != snapshot
        snapshot = merged
        return changed
    }
}
