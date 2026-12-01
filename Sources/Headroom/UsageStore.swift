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
    private let antigravityURL: URL
    private let ompOverride: URL?
    private var baseSnapshot: UsageSnapshot?
    private var lastAntigravityMtime: Date?
    private var directoryWatcher: DispatchSourceFileSystemObject?
    private var antigravityReloadTask: Task<Void, Never>?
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

    func stopWatching() {
        antigravityReloadTask?.cancel()
        antigravityReloadTask = nil
        directoryWatcher?.cancel()
        directoryWatcher = nil
    }

    init(
        cacheURL: URL? = nil,
        antigravityURL: URL? = nil,
        ompOverride: URL? = nil
    ) {
        self.ompOverride = ompOverride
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
        self.antigravityURL = antigravityURL
            ?? resolvedCacheURL.deletingLastPathComponent()
                .appendingPathComponent(AntigravityUsage.cacheFileName)
        loadCache()
        startWatchingAntigravityCache()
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
        guard let omp = OmpPath.resolve(override: ompOverride) else {
            rebuildSnapshot(now: Date())
            if snapshot != nil {
                syncCalendar(onlyIfChanged: false)
            }
            error = UsageError.ompMissing.localizedDescription
            return
        }
        do {
            let data = try await Task.detached {
                try UsageFetcher.fetchJSON(omp: omp, invalidate: force)
            }.value
            baseSnapshot = try UsageSnapshot.decode(data)
            try? data.write(to: cacheURL, options: .atomic)
            rebuildSnapshot(now: Date())
            error = nil
            syncCalendar(onlyIfChanged: false)
        } catch {
            rebuildSnapshot(now: Date())
            self.error = error.localizedDescription
        }
    }

    func tick() {
        let now = Date()
        clock = now
        let currentMtime = antigravityModificationDate()
        let needsRolloverCheck = snapshot?.reports.contains { report in
            report.provider == AntigravityUsage.providerID
                && report.metadata?.source == "antigravity-cli"
                && report.limits.contains { limit in
                    guard let reset = limit.resetsAt else { return false }
                    return now >= reset.addingTimeInterval(60)
                }
        } ?? false
        if currentMtime != lastAntigravityMtime || needsRolloverCheck {
            let changed = rebuildSnapshot(now: now)
            if changed {
                syncCalendar(onlyIfChanged: true)
            }
        }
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
        lastAntigravityMtime = antigravityModificationDate()
        let antigravityReport = AntigravityUsage.loadReport(from: antigravityURL, now: now)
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

    private func antigravityModificationDate() -> Date? {
        let values = try? antigravityURL.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }

    private func startWatchingAntigravityCache() {
        let dirURL = antigravityURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let fd = open(dirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleAntigravityReload()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        directoryWatcher = source
    }

    private func scheduleAntigravityReload() {
        antigravityReloadTask?.cancel()
        antigravityReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            let currentMtime = self.antigravityModificationDate()
            guard currentMtime != self.lastAntigravityMtime else { return }
            let now = Date()
            self.clock = now
            let changed = self.rebuildSnapshot(now: now)
            if changed {
                self.syncCalendar(onlyIfChanged: true)
            }
        }
    }
}
