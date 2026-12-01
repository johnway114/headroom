import Foundation
import HeadroomCore
import Testing

struct AntigravityUsageTests {
    private let samplePayload = Data(
        #"""
        {
          "cwd": "/Users/johnconway/Documents/blas",
          "model": { "id": "Gemini 4 Neon (XHigh)", "display_name": "Gemini 4 Neon (XHigh)", "effort": "xhigh" },
          "version": "1.5.12",
          "product": "antigravity",
          "plan_tier": "Pro",
          "quota": {
            "3p-5h": {
              "remaining_fraction": 1,
              "reset_time": "2026-11-19T22:28:05Z",
              "reset_in_seconds": 17999
            },
            "3p-weekly": {
              "remaining_fraction": 1,
              "reset_time": "2026-11-26T17:28:05Z",
              "reset_in_seconds": 604799
            },
            "gemini-5h": {
              "remaining_fraction": 0.40233997,
              "reset_time": "2026-11-19T18:00:41Z",
              "reset_in_seconds": 1955
            },
            "gemini-weekly": {
              "remaining_fraction": 0.80955285,
              "reset_time": "2026-11-24T23:45:36Z",
              "reset_in_seconds": 454650
            }
          },
          "email": "johnconway114@gmail.com"
        }
        """#.utf8
    )

    private func iso(_ value: String) throws -> Date {
        try Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value)
    }

    @Test func decodesStatusLinePayloadAndFiltersThirdPartyBuckets() throws {
        let fetchedAt = try iso("2026-11-19T17:28:05Z")
        let report = try #require(
            try AntigravityUsage.decodeReport(samplePayload, fetchedAt: fetchedAt, now: fetchedAt)
        )

        #expect(report.provider == "google-antigravity")
        #expect(report.metadata?.email == "johnconway114@gmail.com")
        #expect(report.metadata?.planType == "Pro")
        #expect(report.metadata?.source == "antigravity-cli")
        #expect(report.limits.count == 4)

        let visible = report.displayLimits
        #expect(visible.map { Format.limitLabel($0) } == [
            "Google (5 Hour)",
            "Google (Weekly)",
        ])
        #expect(Format.remainingPercent(visible[0].amount) == 40)
        #expect(Format.remainingPercent(visible[1].amount) == 81)
        #expect(visible[0].resetsAt == (try iso("2026-11-19T18:00:41Z")))
        #expect(visible[1].resetsAt == (try iso("2026-11-24T23:45:36Z")))
        #expect(visible[0].window?.durationMs == 18_000_000)
        #expect(visible[1].window?.durationMs == 604_800_000)
    }

    @Test func rollsOverElapsedResetWindowsAfterGracePeriod() throws {
        let fetchedAt = try iso("2026-11-19T17:28:05Z")
        // 5-hour window reset at 18:00:41Z; checking at 18:05:00Z rolls 5h over while keeping weekly intact.
        let later = try iso("2026-11-19T18:05:00Z")
        let report = try #require(
            try AntigravityUsage.decodeReport(samplePayload, fetchedAt: fetchedAt, now: later)
        )
        let visible = report.displayLimits
        #expect(Format.remainingPercent(visible[0].amount) == 100)
        #expect(visible[0].resetsAt == nil)
        #expect(visible[0].status == "ok")

        #expect(Format.remainingPercent(visible[1].amount) == 81)
        #expect(visible[1].resetsAt == (try iso("2026-11-24T23:45:36Z")))
    }

    @Test func mergesIntoOmpSnapshotWithoutDuplicatingAccount() throws {
        let fetchedAt = try iso("2026-11-19T17:28:05Z")
        let agyReport = try #require(
            try AntigravityUsage.decodeReport(samplePayload, fetchedAt: fetchedAt, now: fetchedAt)
        )

        let base = try UsageSnapshot.decode(Data(#"""
        {"generatedAt":1000,"reports":[
          {"provider":"anthropic","fetchedAt":1000,"limits":[
            {"id":"anthropic:7d","label":"Claude 7 Day","window":{"id":"7d","durationMs":604800000},"amount":{"remainingFraction":0.9},"status":"ok"}
          ]}
        ]}
        """#.utf8))

        let merged = base.merging(agyReport)
        #expect(merged.reports.count == 2)
        #expect(merged.groupedProviders.map(\.provider) == ["google-antigravity", "anthropic"])
        #expect(merged.tightest?.0.provider == "google-antigravity")
        #expect(merged.tightest?.1.id == "google-antigravity:google:default:gemini-5h")

        // Merging a fresher Antigravity snapshot for the same email replaces rather than duplicating.
        let newerFetchedAt = try iso("2026-11-19T17:35:00Z")
        let newerReport = try #require(
            try AntigravityUsage.decodeReport(samplePayload, fetchedAt: newerFetchedAt, now: newerFetchedAt)
        )
        let deduped = merged.merging(newerReport)
        #expect(deduped.reports.count == 2)
        #expect(deduped.reports.filter { $0.provider == "google-antigravity" }.count == 1)

        // Respects hiddenUsageEmails exclusion after merging.
        let hidden = merged.excludingEmails(["gemini:johnconway114@gmail.com"])
        #expect(hidden.reports.map(\.provider) == ["anthropic"])
    }

    @Test func schedulesWeeklyResetInCalendarAndExcludesFiveHourWindow() throws {
        let fetchedAt = try iso("2026-11-19T17:28:05Z")
        let report = try #require(
            try AntigravityUsage.decodeReport(samplePayload, fetchedAt: fetchedAt, now: fetchedAt)
        )
        let snapshot = UsageSnapshot(generatedAt: report.fetchedAt, reports: [report])
        let plan = CalendarResetPlan(snapshot: snapshot, now: fetchedAt)

        #expect(plan.entries.count == 1)
        #expect(plan.entries.first?.title == "Gemini — Google (Weekly) resets (johnconway114@gmail.com)")
        #expect(plan.entries.first?.date == (try iso("2026-11-24T23:45:36Z")))
    }

    @Test func ignoresEmptyOrDisabledQuotaPayloads() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let empty = Data(#"{"product":"antigravity","quota":{}}"#.utf8)
        #expect(try AntigravityUsage.decodeReport(empty, fetchedAt: now, now: now) == nil)

        let disabled = Data(#"""
        {"quota":{"gemini-5h":{"remaining_fraction":0.5,"disabled":true}}}
        """#.utf8)
        #expect(try AntigravityUsage.decodeReport(disabled, fetchedAt: now, now: now) == nil)
    }

    @Test func marksZeroRemainingAsExhaustedAndUsesResetInSecondsFallback() throws {
        let fetchedAt = try iso("2026-11-19T17:00:00Z")
        let payload = Data(#"""
        {"quota":{"gemini-5h":{"remaining_fraction":0,"reset_in_seconds":3600}}}
        """#.utf8)
        let report = try #require(
            try AntigravityUsage.decodeReport(payload, fetchedAt: fetchedAt, now: fetchedAt)
        )
        let limit = try #require(report.displayLimits.first)
        #expect(limit.isExhausted == true)
        #expect(limit.status == "exhausted")
        #expect(limit.resetsAt == (try iso("2026-11-19T18:00:00Z")))
    }
}
