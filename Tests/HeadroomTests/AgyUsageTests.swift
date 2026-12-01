import Foundation
import HeadroomCore
import Testing

struct AgyUsageTests {
    /// Real output of `agy -p "/usage" --output-format json` (agy 1.5.21), recorded 2026-12-01.
    /// It carries no account identifier. The Claude and GPT weekly pool was exhausted and its
    /// 5-hour bucket disabled; both Gemini windows were nearly untouched.
    private func recorded() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "agy-usage", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func iso(_ value: String) throws -> Date {
        try Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value)
    }

    @Test func decodesRecordedUsageIntoOneRowPerModelGroupAndWindow() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let report = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        #expect(report.provider == "google-antigravity")
        #expect(report.metadata?.source == "agy /usage")
        #expect(report.unavailableReason == nil)
        // The disabled 3p-5h bucket and the whole Claude and GPT pool are dropped.
        #expect(report.limits.count == 2)

        let gemini = report.displayLimits
        #expect(gemini.map { Format.limitLabel($0) } == ["Gemini (5 Hour)", "Gemini (Weekly)"])
        #expect(Format.remainingPercent(gemini[0].amount) == 100)
        #expect(Format.remainingPercent(gemini[1].amount) == 100)
        #expect(gemini[0].amount.remainingFraction == 0.9999293088912964)
        #expect(gemini[1].amount.usedFraction ?? 0 > 0)
        #expect(gemini[0].resetsAt == (try iso("2026-12-01T13:16:59Z")))
        #expect(gemini[1].resetsAt == (try iso("2026-12-08T08:16:59Z")))
        #expect(gemini[0].window?.durationMs == 18_000_000)
        #expect(gemini[1].window?.durationMs == 604_800_000)
        #expect(gemini.allSatisfy { $0.status == "ok" })
        #expect(report.metadata?.limitReached == false)
    }

    @Test func ignoresTheClaudeAndGptPoolEntirely() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let report = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        // The recording has an exhausted Claude and GPT weekly pool; none of it is shown or counted.
        #expect(report.limits.count == 2)
        #expect(report.popoverLimits.map { Format.limitLabel($0) } == ["Gemini (5 Hour)", "Gemini (Weekly)"])
        #expect(report.limits.allSatisfy { !$0.id.contains("3p") && !$0.label.contains("Claude") })
        #expect(report.metadata?.limitReached == false)

        let snapshot = UsageSnapshot(generatedAt: report.fetchedAt, reports: [report])
        #expect(snapshot.tightest?.1.id == "google-antigravity:gemini:default:gemini-5h")
        #expect(snapshot.groupedProviders.first?.minRemaining ?? 0 > 0.99)
        #expect(Format.tooltip(for: snapshot) == "Gemini: Gemini (5 Hour) 100% · Gemini (Weekly) 100%")
        let plan = CalendarResetPlan(snapshot: snapshot, now: fetchedAt)
        #expect(plan.entries.map(\.title) == ["Gemini — Gemini (Weekly) resets"])
        #expect(plan.entries.first?.date == (try iso("2026-12-08T08:16:59Z")))

        // A payload with only the Claude and GPT pool has nothing to show.
        let only3p = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-05T17:06:31Z"}]}
        ]}}}
        """#.utf8)
        #expect(throws: AgyUsageError.self) { try AgyUsage.decodeReport(only3p, fetchedAt: fetchedAt) }
    }

    @Test func exhaustedGeminiWeeklyReadsZeroWithItsReset() throws {
        let payload = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-03T09:53:25Z"},
            {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","disabled":true,"remaining_fraction":1}
          ]}
        ]}}}
        """#.utf8)
        let report = try AgyUsage.decodeReport(payload, fetchedAt: try iso("2026-12-01T08:00:00Z"))
        let weekly = try #require(report.displayLimits.first)
        #expect(report.displayLimits.count == 1)
        #expect(Format.limitLabel(weekly) == "Gemini (Weekly)")
        #expect(weekly.isExhausted)
        #expect(weekly.status == "exhausted")
        #expect(weekly.resetsAt == (try iso("2026-12-03T09:53:25Z")))
        #expect(report.metadata?.limitReached == true)
        #expect(report.metadata?.allowed == false)
    }

    @Test func toleratesPreambleAndClampsFractions() throws {
        let payload = Data(#"""
        warning: something printed first
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":1.2,"reset_time":"2026-12-08T08:16:59.500Z"}
          ]}
        ]}}}
        """#.utf8)
        let report = try AgyUsage.decodeReport(payload, fetchedAt: try iso("2026-12-01T08:00:00Z"))
        let weekly = try #require(report.displayLimits.first)
        #expect(weekly.amount.remainingFraction == 1)
        #expect(weekly.resetsAt != nil)
    }

    @Test func rejectsOutputItCannotTrust() throws {
        let now = Date()
        func failure(_ text: String) -> AgyUsageError? {
            do {
                _ = try AgyUsage.decodeReport(Data(text.utf8), fetchedAt: now)
                return nil
            } catch {
                return error as? AgyUsageError
            }
        }

        guard case .commandFailed(let message) = failure(#"{"status":"ERROR","response":"Please sign in\nAuthentication required"}"#) else {
            Issue.record("expected commandFailed")
            return
        }
        #expect(message == "Authentication required")

        guard case .unrecognised = failure("not json at all") else { Issue.record("expected unrecognised"); return }
        guard case .unrecognised = failure(#"{"status":"SUCCESS","command":{"name":"quota"}}"#) else { Issue.record("expected unrecognised"); return }
        guard case .unrecognised = failure(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#) else { Issue.record("expected unrecognised"); return }
        guard case .unrecognised = failure(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","disabled":true,"remaining_fraction":1}]}]}}}
        """#) else { Issue.record("expected unrecognised"); return }
    }

    @Test func unavailableReportShowsReasonInsteadOfZero() throws {
        let now = try iso("2026-12-01T08:17:00Z")
        let unavailable = AgyUsage.unavailableReport(reason: "agy /usage failed (1): not signed in", fetchedAt: now)
        #expect(unavailable.limits.isEmpty)
        #expect(unavailable.unavailableReason == "agy /usage failed (1): not signed in")

        let snapshot = UsageSnapshot(generatedAt: unavailable.fetchedAt, reports: [unavailable])
        #expect(snapshot.tightest == nil)
        #expect(Format.tooltip(for: snapshot) == "Gemini: not available")
        #expect(CalendarResetPlan(snapshot: snapshot, now: now).entries.isEmpty)
    }

    // MARK: On-demand readings

    @Test func aReadingIsCurrentForFifteenMinutesAndUntilAnyWindowResets() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let report = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        #expect(!AgyUsage.isStale(report, now: try iso("2026-12-01T08:31:00Z")))
        #expect(AgyUsage.isStale(report, now: try iso("2026-12-01T08:32:30Z")))

        // Taken just before the 5-hour window resets at 13:16:59: stale once it has.
        let nearReset = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T13:10:00Z"))
        #expect(!AgyUsage.isStale(nearReset, now: try iso("2026-12-01T13:16:00Z")))
        #expect(AgyUsage.isStale(nearReset, now: try iso("2026-12-01T13:17:00Z")))

        // Placeholders and failures carry no numbers, so there is nothing to go stale.
        #expect(!AgyUsage.isStale(AgyUsage.awaitingReadReport(), now: .distantFuture))
        #expect(!AgyUsage.isStale(AgyUsage.unavailableReport(reason: "x", fetchedAt: fetchedAt), now: .distantFuture))
    }

    @Test func aStaleReadingIsListedWithItsAgeButNeverDrivesTheMarkTooltipOrCalendar() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let reading = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        let fresh = AgyUsage.presenting(reading, now: try iso("2026-12-01T08:29:00Z"))
        #expect(fresh.stale == nil)
        #expect(Format.readingCaption(fresh, now: try iso("2026-12-01T08:29:00Z")) == "read 12 min ago")
        #expect(fresh.displayLimits.count == 2)

        let later = try iso("2026-12-01T11:22:00Z")
        let stale = AgyUsage.presenting(reading, now: later)
        #expect(stale.stale == true)
        #expect(stale.displayLimits.isEmpty)
        #expect(stale.popoverLimits.map { Format.limitLabel($0) } == ["Gemini (5 Hour)", "Gemini (Weekly)"])
        #expect(Format.readingCaption(stale, now: later) == "read 3 h 5 min ago · out of date, click refresh")

        let snapshot = UsageSnapshot(generatedAt: stale.fetchedAt, reports: [stale])
        #expect(snapshot.tightest == nil)
        #expect(Format.tooltip(for: snapshot) == "Gemini: not current")
        #expect(CalendarResetPlan(snapshot: snapshot, now: later).entries.isEmpty)
    }

    @Test func beforeTheFirstReadingItAsksTheOwnerToClickRefresh() throws {
        let placeholder = AgyUsage.awaitingReadReport()
        #expect(placeholder.limits.isEmpty)
        #expect(Format.readingCaption(placeholder) == "Click refresh to read Gemini usage")

        let snapshot = UsageSnapshot(generatedAt: 0, reports: [placeholder])
        #expect(snapshot.tightest == nil)
        #expect(Format.tooltip(for: snapshot) == "Gemini: not read yet")
    }

    @Test func readAgeIsPlainLanguage() throws {
        let t = try iso("2026-12-01T08:00:00Z")
        #expect(Format.readAge(t, now: t.addingTimeInterval(20)) == "just now")
        #expect(Format.readAge(t, now: t.addingTimeInterval(12 * 60 + 5)) == "12 min ago")
        #expect(Format.readAge(t, now: t.addingTimeInterval(3 * 3600)) == "3 h ago")
        #expect(Format.readAge(t, now: t.addingTimeInterval(2 * 86_400 + 3600)) == "2 d ago")
    }

    @Test func aFailedReadKeepsThePreviousReadingUnderTheReason() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let reading = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)
        let failedAt = try iso("2026-12-01T09:00:00Z")

        let kept = AgyUsage.failedReport(reason: "timed out", previous: reading, failedAt: failedAt)
        #expect(kept.unavailableReason == "timed out")
        #expect(kept.limits == reading.limits)
        #expect(kept.fetchedAt == reading.fetchedAt)   // still dated by when it was really read

        let none = AgyUsage.failedReport(reason: "timed out", previous: nil, failedAt: failedAt)
        #expect(none.limits.isEmpty)
        #expect(none.unavailableReason == "timed out")
        let afterPlaceholder = AgyUsage.failedReport(reason: "x", previous: AgyUsage.awaitingReadReport(), failedAt: failedAt)
        #expect(afterPlaceholder.limits.isEmpty)
    }

    @Test func opensReadOnlyWhenNothingWasReadRecentlyAndTheReadingIsMissingOrOld() throws {
        let reading = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:17:00Z"))
        let t = { (s: String) throws -> Date in try iso(s) }

        // Nothing read yet.
        #expect(AgyUsage.isDueOnOpen(nil, lastAttempt: nil, now: try t("2026-12-01T08:20:00Z")))
        #expect(AgyUsage.isDueOnOpen(AgyUsage.awaitingReadReport(), lastAttempt: nil, now: try t("2026-12-01T08:20:00Z")))
        // Current reading: no.
        #expect(!AgyUsage.isDueOnOpen(reading, lastAttempt: nil, now: try t("2026-12-01T08:30:00Z")))
        // Older than 15 minutes: yes, but not if a read (even a failed one) just happened.
        #expect(AgyUsage.isDueOnOpen(reading, lastAttempt: nil, now: try t("2026-12-01T08:40:00Z")))
        #expect(!AgyUsage.isDueOnOpen(reading, lastAttempt: try t("2026-12-01T08:38:00Z"), now: try t("2026-12-01T08:40:00Z")))
        #expect(AgyUsage.isDueOnOpen(reading, lastAttempt: try t("2026-12-01T08:20:00Z"), now: try t("2026-12-01T08:40:00Z")))
    }

    @Test func lastReadingSurvivesARelaunchAsQuotaNumbersOnly() throws {
        let reading = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:17:00Z"))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-reading-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        AgyUsage.saveReading(reading, to: url)
        let loaded = try #require(AgyUsage.loadReading(from: url))
        #expect(loaded.limits == reading.limits)
        #expect(loaded.fetchedAt == reading.fetchedAt)

        // The file holds only the report: no tokens, e-mail or account identifiers exist in it to leak.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("@"))
        #expect(!text.lowercased().contains("token"))

        // A failed read or placeholder is never saved over a good reading.
        AgyUsage.saveReading(AgyUsage.failedReport(reason: "x", previous: reading, failedAt: Date()), to: url)
        AgyUsage.saveReading(AgyUsage.awaitingReadReport(), to: url)
        #expect(AgyUsage.loadReading(from: url)?.fetchedAt == reading.fetchedAt)
        #expect(AgyUsage.loadReading(from: URL(fileURLWithPath: "/nonexistent/x.json")) == nil)
    }

    @Test func mergesWithOmpSnapshotWithoutMakingItLookFresher() throws {
        let base = try UsageSnapshot.decode(Data(#"""
        {"generatedAt":1000,"reports":[
          {"provider":"anthropic","fetchedAt":1000,"limits":[
            {"id":"anthropic:7d","label":"Claude 7 Day","window":{"id":"7d","durationMs":604800000},"amount":{"remainingFraction":0.9},"status":"ok"}
          ]}
        ]}
        """#.utf8))
        let first = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:17:00Z"))
        let second = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:32:00Z"))

        let merged = base.merging(AgyUsage.awaitingReadReport()).merging(first).merging(second)
        #expect(merged.reports.count == 2)
        #expect(merged.reports.filter { $0.provider == "google-antigravity" }.first?.fetchedAt == second.fetchedAt)
        // The omp snapshot's age is not reset by a Gemini reading.
        #expect(merged.generatedAt == 1000)
    }

    // MARK: Running the CLI

    private func script(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-agy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("agy")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func runsAgyWithTheUsageCommandAndNoSecretsInTheEnvironment() throws {
        setenv("GEMINI_API_KEY", "must-not-leak", 1)
        defer { unsetenv("GEMINI_API_KEY") }
        let fixture = Bundle.module.url(forResource: "agy-usage", withExtension: "json").map(\.path) ?? ""
        let agy = try script(#"""
        [ "$1" = "-p" ] && [ "$2" = "/usage" ] && [ "$3" = "--output-format" ] && [ "$4" = "json" ] || { echo "bad args: $*" >&2; exit 64; }
        [ -z "$GEMINI_API_KEY" ] || { echo "leaked key" >&2; exit 65; }
        cat "\#(fixture)"
        """#)
        defer { try? FileManager.default.removeItem(at: agy.deletingLastPathComponent()) }

        let data = try AgyUsageFetcher.fetchJSON(agy: agy, timeout: 10)
        let report = try AgyUsage.decodeReport(data, fetchedAt: Date())
        #expect(report.popoverLimits.count == 2)
    }

    @Test func reportsFailuresWithTheirReason() throws {
        let failing = try script(#"echo "not signed in" >&2; exit 3"#)
        defer { try? FileManager.default.removeItem(at: failing.deletingLastPathComponent()) }
        #expect(throws: AgyUsageError.exited(3, "not signed in")) {
            try AgyUsageFetcher.fetchJSON(agy: failing, timeout: 10)
        }

        let hanging = try script("sleep 20")
        defer { try? FileManager.default.removeItem(at: hanging.deletingLastPathComponent()) }
        #expect(throws: AgyUsageError.timedOut(1)) {
            try AgyUsageFetcher.fetchJSON(agy: hanging, timeout: 1)
        }

        #expect(throws: (any Error).self) {
            try AgyUsageFetcher.fetchJSON(agy: URL(fileURLWithPath: "/nonexistent/agy"), timeout: 1)
        }
    }

    @Test func messagesNameTheProblem() {
        #expect(AgyUsageError.notInstalled.localizedDescription.contains("agy"))
        #expect(AgyUsageError.timedOut(30).localizedDescription.contains("30 seconds"))
        #expect(AgyUsageError.exited(2, "").localizedDescription == "agy /usage exited with code 2")
    }
}
