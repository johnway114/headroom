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
        // The disabled 3p-5h bucket is dropped; three live buckets remain.
        #expect(report.limits.count == 3)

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

    @Test func listsClaudeAndGptPoolInPopoverOnly() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let report = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        let listed = report.popoverLimits
        #expect(listed.map { Format.limitLabel($0) } == [
            "Gemini (5 Hour)", "Gemini (Weekly)", "Claude and GPT (Weekly)",
        ])
        let thirdParty = try #require(listed.last)
        #expect(Format.remainingPercent(thirdParty.amount) == 0)
        #expect(thirdParty.isExhausted)
        #expect(thirdParty.resetsAt == (try iso("2026-12-05T17:06:31Z")))

        // A spent Claude/GPT pool must not drag the menu bar, the tooltip or Calendar.
        let snapshot = UsageSnapshot(generatedAt: report.fetchedAt, reports: [report])
        #expect(snapshot.tightest?.1.id == "google-antigravity:gemini:default:gemini-5h")
        #expect(snapshot.groupedProviders.first?.minRemaining ?? 0 > 0.99)
        #expect(!Format.tooltip(for: snapshot).contains("Claude"))
        let plan = CalendarResetPlan(snapshot: snapshot, now: fetchedAt)
        #expect(plan.entries.map(\.title) == ["Gemini — Gemini (Weekly) resets"])
        #expect(plan.entries.first?.date == (try iso("2026-12-08T08:16:59Z")))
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

    @Test func asksAgyAgainOnceAWindowHasReset() throws {
        let fetchedAt = try iso("2026-12-01T08:17:00Z")
        let report = try AgyUsage.decodeReport(try recorded(), fetchedAt: fetchedAt)

        #expect(!AgyUsage.needsRefresh(report, now: try iso("2026-12-01T13:16:00Z")))
        // The 5-hour window resets at 13:16:59; a short grace avoids racing the server.
        #expect(!AgyUsage.needsRefresh(report, now: try iso("2026-12-01T13:17:05Z")))
        #expect(AgyUsage.needsRefresh(report, now: try iso("2026-12-01T13:17:30Z")))

        // A report taken after that reset describes the new window.
        let later = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T13:30:00Z"))
        #expect(!AgyUsage.needsRefresh(later, now: try iso("2026-12-01T13:31:00Z")))

        #expect(!AgyUsage.needsRefresh(AgyUsage.unavailableReport(reason: "x", fetchedAt: fetchedAt), now: .distantFuture))
    }

    @Test func mergesWithOmpSnapshotAndReplacesPreviousRead() throws {
        let base = try UsageSnapshot.decode(Data(#"""
        {"generatedAt":1000,"reports":[
          {"provider":"anthropic","fetchedAt":1000,"limits":[
            {"id":"anthropic:7d","label":"Claude 7 Day","window":{"id":"7d","durationMs":604800000},"amount":{"remainingFraction":0.9},"status":"ok"}
          ]}
        ]}
        """#.utf8))
        let first = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:17:00Z"))
        let second = try AgyUsage.decodeReport(try recorded(), fetchedAt: try iso("2026-12-01T08:32:00Z"))

        let merged = base.merging(first).merging(second)
        #expect(merged.reports.count == 2)
        #expect(merged.reports.filter { $0.provider == "google-antigravity" }.first?.fetchedAt == second.fetchedAt)

        // An unavailable read replaces the numbers, so a failed refresh never leaves stale ones on screen.
        let failed = AgyUsage.unavailableReport(reason: "timed out", fetchedAt: try iso("2026-12-01T08:47:00Z"))
        let afterFailure = merged.merging(failed)
        #expect(afterFailure.reports.filter { $0.provider == "google-antigravity" }.first?.limits.isEmpty == true)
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
        let fixture = try Bundle.module.url(forResource: "agy-usage", withExtension: "json").map(\.path) ?? ""
        let agy = try script(#"""
        [ "$1" = "-p" ] && [ "$2" = "/usage" ] && [ "$3" = "--output-format" ] && [ "$4" = "json" ] || { echo "bad args: $*" >&2; exit 64; }
        [ -z "$GEMINI_API_KEY" ] || { echo "leaked key" >&2; exit 65; }
        cat "\#(fixture)"
        """#)
        defer { try? FileManager.default.removeItem(at: agy.deletingLastPathComponent()) }

        let data = try AgyUsageFetcher.fetchJSON(agy: agy, timeout: 10)
        let report = try AgyUsage.decodeReport(data, fetchedAt: Date())
        #expect(report.popoverLimits.count == 3)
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
