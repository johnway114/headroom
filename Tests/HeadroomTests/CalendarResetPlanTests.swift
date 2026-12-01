import Foundation
import HeadroomCore
import Testing

struct CalendarResetPlanTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func snapshot(reset: Double?, status: String = "ok", fetchedAt: Double = 1) throws -> UsageSnapshot {
        let window = reset.map { "\"resetsAt\":\($0)" } ?? ""
        return try UsageSnapshot.decode(Data("""
        {"generatedAt":1,"reports":[{"provider":"openai-codex","fetchedAt":\(fetchedAt),"metadata":{"accountId":"one"},"limits":[{"id":"weekly","label":"Weekly","status":"\(status)","amount":{"remainingFraction":1},"window":{\(window)}}]}]}
        """.utf8))
    }

    @Test func manualResetMovesSameWindowRatherThanCreatingAnother() throws {
        let before = CalendarResetPlan(snapshot: try snapshot(reset: 1_100_000_000), now: now)
        let after = CalendarResetPlan(snapshot: try snapshot(reset: 1_200_000_000, fetchedAt: 999), now: now)
        let old = try #require(before.entries.first)
        let new = try #require(after.entries.first)
        #expect(old.key == new.key)
        #expect(old.date == Date(timeIntervalSince1970: 1_100_000))
        #expect(new.date == Date(timeIntervalSince1970: 1_200_000))
        #expect(after.removedKeys.isEmpty)
    }

    @Test func explicitNoResetAndElapsedDatesRemoveKnownEvent() throws {
        let future = CalendarResetPlan(snapshot: try snapshot(reset: 1_100_000_000), now: now)
        let key = try #require(future.entries.first?.key)
        for reset in [nil, 999_999_000, 1_000_000_000] as [Double?] {
            let plan = CalendarResetPlan(snapshot: try snapshot(reset: reset), now: now)
            #expect(plan.entries.isEmpty)
            #expect(plan.removedKeys == [key])
        }
    }

    @Test func failedAndMissingWindowsPreservePreviousCalendarState() throws {
        for status in ["error", "unknown", "unavailable"] {
            let plan = CalendarResetPlan(snapshot: try snapshot(reset: nil, status: status), now: now)
            #expect(plan.entries.isEmpty)
            #expect(plan.removedKeys.isEmpty)
        }
        let missing = try UsageSnapshot.decode(Data(#"{"generatedAt":1,"reports":[]}"#.utf8))
        let plan = CalendarResetPlan(snapshot: missing, now: now)
        #expect(plan.entries.isEmpty)
        #expect(plan.removedKeys.isEmpty)
    }

    @Test func accountsAndWindowsStayIndependent() throws {
        var data = try snapshot(reset: 1_100_000_000)
        let first = try #require(data.reports.first)
        var second = first
        second.metadata = try JSONDecoder().decode(ProviderMetadata.self, from: Data(#"{"accountId":"two"}"#.utf8))
        var extra = try #require(second.limits.first)
        extra.id = "monthly"
        second.limits.append(extra)
        data.reports.append(second)
        let plan = CalendarResetPlan(snapshot: data, now: now)
        #expect(Set(plan.entries.map(\.key)).count == 3)
        let firstKey = try #require(CalendarResetPlan(snapshot: try snapshot(reset: 1_100_000_000), now: now).entries.first?.key)
        #expect(plan.entries.filter { $0.key == firstKey }.count == 1)
    }

    @Test func invalidTimestampDoesNotDeleteKnownEvent() throws {
        var data = try snapshot(reset: 1_100_000_000)
        data.reports[0].limits[0].window?.resetsAt = .infinity
        let plan = CalendarResetPlan(snapshot: data, now: now)
        #expect(plan.entries.isEmpty)
        #expect(plan.removedKeys.isEmpty)
    }

    @Test func excludedFiveHourWindowsRemovePreviouslyScheduledEvent() throws {
        let original = try snapshot(reset: 1_100_000_000)
        let key = try #require(CalendarResetPlan(snapshot: original, now: now).entries.first?.key)
        for representation in ["duration", "scope", "window", "label"] {
            var data = original
            switch representation {
            case "duration":
                data.reports[0].limits[0].window?.durationMs = 18_000_000
            case "scope":
                data.reports[0].limits[0].scope = try JSONDecoder().decode(
                    LimitScope.self, from: Data(#"{"windowId":"5h"}"#.utf8)
                )
            case "window":
                data.reports[0].limits[0].window?.id = "5h"
            default:
                data.reports[0].limits[0].label = "5 Hour"
            }
            let plan = CalendarResetPlan(snapshot: data, now: now)
            #expect(plan.entries.isEmpty)
            #expect(plan.removedKeys == [key])
        }
    }

    @Test func fableExclusionRemovesEventEvenWhenWindowFetchFails() throws {
        let original = try snapshot(reset: 1_100_000_000)
        let key = try #require(CalendarResetPlan(snapshot: original, now: now).entries.first?.key)
        for representation in ["label", "tier", "model"] {
            var data = original
            data.reports[0].limits[0].status = "error"
            if representation == "label" {
                data.reports[0].limits[0].label = "Weekly (Fable)"
            } else {
                let scope = representation == "tier" ? #"{"tier":"fable"}"# : #"{"modelId":"claude-fable"}"#
                data.reports[0].limits[0].scope = try JSONDecoder().decode(LimitScope.self, from: Data(scope.utf8))
            }
            let plan = CalendarResetPlan(snapshot: data, now: now)
            #expect(plan.entries.isEmpty)
            #expect(plan.removedKeys == [key])
        }
    }

    @Test(arguments: ["opencode", "opencode-go", "opencode-zen"])
    func openCodeIsExcludedButCodexWeeklyRemains(provider: String) throws {
        var data = try snapshot(reset: 1_100_000_000)
        var openCode = try #require(data.reports.first)
        openCode.provider = provider
        data.reports.append(openCode)
        let plan = CalendarResetPlan(snapshot: data, now: now)
        #expect(plan.entries.map(\.date) == [Date(timeIntervalSince1970: 1_100_000)])
        #expect(plan.removedKeys.count == 1)
        #expect(!plan.removedKeys.contains(try #require(plan.entries.first?.key)))
    }
}
