import Foundation
import HeadroomCore
import Testing

struct UsageDecodingTests {
    @Test func decodesLiveFixture() throws {
        let url = try #require(Bundle.module.url(forResource: "fixture", withExtension: "json"))
        let snapshot = try UsageSnapshot.decode(Data(contentsOf: url))

        #expect(snapshot.reports.count == 3)
        #expect(snapshot.tightest?.0.provider == "anthropic")
        #expect(snapshot.tightest?.1.id == "anthropic:7d")
        #expect(snapshot.tightest?.1.isExhausted == true)

        let groups = snapshot.groupedProviders
        #expect(groups.first?.provider == "anthropic")
        #expect(groups.map(\.provider).sorted() == ["anthropic", "kimi-code", "openai-codex"].sorted())

        let fable = snapshot.reports
            .first { $0.provider == "anthropic" }?
            .limits.first { $0.id == "anthropic:7d:fable" }
        #expect(Format.remainingPercent(fable!.amount) == 66)

        let codex = snapshot.reports.first { $0.provider == "openai-codex" }
        #expect(codex?.resetCredits?.availableCount == 1)
        #expect(codex?.metadata?.planType == "pro")
    }

    @Test func ignoresPreambleBeforeJSON() throws {
        let raw = Data("warn: stale\n{\"generatedAt\":1,\"reports\":[]}".utf8)
        let snapshot = try UsageSnapshot.decode(raw)
        #expect(snapshot.reports.isEmpty)
        #expect(snapshot.generatedAt == 1)
    }

    @Test func excludesConfiguredAccountEmails() throws {
        let raw = Data(
            #"{"generatedAt":1,"reports":[{"provider":"google-antigravity","fetchedAt":1,"limits":[],"metadata":{"email":"john@threefold.eco"}},{"provider":"google-antigravity","fetchedAt":1,"limits":[],"metadata":{"email":"johnconway114@gmail.com"}}]}"#
                .utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        let visible = snapshot.excludingEmails(["JOHN@THREEFOLD.ECO"])
        #expect(visible.reports.count == 1)
        #expect(visible.reports.first?.metadata?.email == "johnconway114@gmail.com")

        // Provider-scoped exclusion
        let scoped = snapshot.excludingEmails(["google-antigravity:john@threefold.eco"])
        #expect(scoped.reports.count == 1)
        #expect(scoped.reports.first?.metadata?.email == "johnconway114@gmail.com")

        // Provider-scoped exclusion using alias
        let aliased = snapshot.excludingEmails(["gemini:john@threefold.eco"])
        #expect(aliased.reports.count == 1)
        #expect(aliased.reports.first?.metadata?.email == "johnconway114@gmail.com")

        // Different provider email does not exclude google
        let mismatched = snapshot.excludingEmails(["openai:john@threefold.eco"])
        #expect(mismatched.reports.count == 2)
    }

    @Test func formatsLimitLabelsAndSorts() throws {
        let google5h = UsageLimit(
            id: "google-antigravity:google:default:gemini-5h",
            label: "Usage (Google)",
            window: LimitWindow(id: "5h", label: "5 Hour", durationMs: 18_000_000),
            amount: LimitAmount(remainingFraction: 0.88),
            status: "ok"
        )
        let googleWeekly = UsageLimit(
            id: "google-antigravity:google:default:gemini-weekly",
            label: "Usage (Google)",
            window: LimitWindow(id: "weekly", label: "Weekly", durationMs: 604_800_000),
            amount: LimitAmount(remainingFraction: 0.97),
            status: "ok"
        )
        let anthropicWeekly = UsageLimit(
            id: "google-antigravity:anthropic:default:3p-weekly",
            label: "Usage (Anthropic)",
            window: LimitWindow(id: "weekly", label: "Weekly", durationMs: 604_800_000),
            amount: LimitAmount(remainingFraction: 1.0),
            status: "ok"
        )
        let openaiWeekly = UsageLimit(
            id: "google-antigravity:openai:default:3p-weekly",
            label: "Usage (OpenAI)",
            window: LimitWindow(id: "weekly", label: "Weekly", durationMs: 604_800_000),
            amount: LimitAmount(remainingFraction: 1.0),
            status: "ok"
        )
        let anthropic5h = UsageLimit(
            id: "google-antigravity:anthropic:default:3p-5h",
            label: "Usage (Anthropic)",
            window: LimitWindow(id: "5h", label: "5 Hour", durationMs: 18_000_000),
            amount: LimitAmount(remainingFraction: 1.0),
            status: "ok"
        )
        let openai5h = UsageLimit(
            id: "google-antigravity:openai:default:3p-5h",
            label: "Usage (OpenAI)",
            window: LimitWindow(id: "5h", label: "5 Hour", durationMs: 18_000_000),
            amount: LimitAmount(remainingFraction: 1.0),
            status: "ok"
        )

        #expect(Format.limitLabel(google5h) == "Google (5 Hour)")
        #expect(Format.limitLabel(googleWeekly) == "Google (Weekly)")
        #expect(Format.limitLabel(anthropic5h) == "Anthropic (5 Hour)")
        #expect(Format.limitLabel(anthropicWeekly) == "Anthropic (Weekly)")
        #expect(Format.limitLabel(openai5h) == "OpenAI (5 Hour)")
        #expect(Format.limitLabel(openaiWeekly) == "OpenAI (Weekly)")

        let report = ProviderReport(
            provider: "google-antigravity",
            fetchedAt: 1,
            limits: [googleWeekly, anthropicWeekly, openaiWeekly, google5h, anthropic5h, openai5h]
        )
        let sortedLabels = report.displayLimits.map { Format.limitLabel($0) }
        #expect(sortedLabels == [
            "Google (5 Hour)",
            "Google (Weekly)"
        ])
        #expect(report.limits.count == 6)
    }

    @Test func excludesXAIFromGroupedProviders() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[
              {"provider":"xai-oauth","fetchedAt":1,"limits":[{"id":"xai-oauth:credits:1w","label":"SuperGrok Weekly Credits","amount":{"remainingFraction":0.1},"status":"ok"}]},
              {"provider":"xai","fetchedAt":1,"limits":[{"id":"xai:grok","label":"Grok","amount":{"remainingFraction":0.05},"status":"ok"}]},
              {"provider":"anthropic","fetchedAt":1,"limits":[{"id":"anthropic:5h","label":"Claude 5 Hour","amount":{"remainingFraction":0.8},"status":"ok"}]}
            ]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        #expect(snapshot.reports.count == 3)
        #expect(snapshot.groupedProviders.map(\.provider) == ["anthropic"])
        #expect(snapshot.tightest?.0.provider == "anthropic")
        #expect(snapshot.tightest?.1.id == "anthropic:5h")
    }

    @Test func tightestIgnoresHiddenAntigravityWindows() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[{"provider":"google-antigravity","fetchedAt":1,"limits":[
              {"id":"google-antigravity:google:default:gemini-5h","label":"Usage (Google)","window":{"id":"5h","label":"5 Hour","durationMs":18000000},"amount":{"remainingFraction":0.5},"status":"ok"},
              {"id":"google-antigravity:anthropic:default:3p-5h","label":"Usage (Anthropic)","window":{"id":"5h","label":"5 Hour","durationMs":18000000},"amount":{"remainingFraction":0},"status":"exhausted"}
            ]}]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        #expect(snapshot.tightest?.1.id == "google-antigravity:google:default:gemini-5h")
        #expect(snapshot.groupedProviders.first?.minRemaining == 0.50)
    }

    @Test func overallSummarizesTightestOpencodeWindow() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[{"provider":"opencode-go","fetchedAt":1,"limits":[
              {"id":"opencode-go:5h","label":"5 Hour limit","window":{"id":"5h","label":"5 Hour","durationMs":18000000,"resetsAt":1790051894406},"amount":{"remainingFraction":1},"status":"ok"},
              {"id":"opencode-go:monthly","label":"Monthly limit","window":{"id":"monthly","label":"Monthly","resetsAt":1792625533000},"amount":{"remainingFraction":0.42},"status":"ok"}
            ]}]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        let group = try #require(snapshot.groupedProviders.first)
        let overall = try #require(group.overallLimit)
        #expect(overall.id == "opencode-go:overall")
        #expect(overall.label == "Overall")
        #expect(overall.remainingShare == 0.42)
        #expect(overall.resetsAt == Date(timeIntervalSince1970: 1_792_625_533))
        #expect(Format.limitLabel(overall) == "Overall")
    }

    @Test func overallAbsentForUnlistedProviders() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[{"provider":"anthropic","fetchedAt":1,"limits":[
              {"id":"anthropic:5h","label":"Claude 5 Hour","window":{"id":"5h","label":"5 Hour","durationMs":18000000},"amount":{"remainingFraction":0.89},"status":"ok"}
            ]}]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        #expect(snapshot.groupedProviders.first?.overallLimit == nil)
    }

    @Test func anthropicExcludesFableFromDisplayLimits() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[
              {
                "provider":"anthropic",
                "fetchedAt":1,
                "metadata":{"email":"johnconway114@icloud.com"},
                "limits":[
                  {"id":"anthropic:5h","label":"Claude 5 Hour","window":{"id":"5h","durationMs":18000000},"amount":{"remainingFraction":1},"status":"ok"},
                  {"id":"anthropic:7d","label":"Claude 7 Day","window":{"id":"7d","durationMs":604800000},"amount":{"remainingFraction":0},"status":"exhausted"},
                  {"id":"anthropic:7d:fable","label":"Claude 7 Day (Fable)","scope":{"tier":"fable"},"window":{"id":"7d","durationMs":604800000},"amount":{"remainingFraction":1},"status":"ok"}
                ]
              }
            ]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        let icloud = try #require(snapshot.reports.first)
        let limits = icloud.displayLimits
        #expect(limits.map(\.id) == ["anthropic:5h", "anthropic:7d"])
    }
}

struct FormatTests {
    @Test func remainingRoundsFloatNoise() {
        var amount = LimitAmount(
            used: 34,
            limit: 100,
            remaining: 66,
            usedFraction: 0.34,
            remainingFraction: 0.6599999999999999,
            unit: "percent"
        )
        #expect(Format.remainingPercent(amount) == 66)

        amount.remainingFraction = nil
        amount.remaining = 46
        amount.limit = 100
        #expect(Format.remainingPercent(amount) == 46)
    }

    @Test func resetCompactsWindows() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(Format.reset(now.addingTimeInterval(45), now: now) == "45s")
        #expect(Format.reset(now.addingTimeInterval(12 * 60), now: now) == "12m")
        #expect(Format.reset(now.addingTimeInterval(8 * 3600 + 14 * 60), now: now) == "8h14m")
        #expect(Format.reset(now.addingTimeInterval(2 * 86_400 + 3 * 3600), now: now) == "2d3h")
    }

    @Test func providerTitles() {
        #expect(ProviderStyle.title("openai-codex") == "OpenAI")
        #expect(ProviderStyle.title("openai") == "OpenAI")
        #expect(ProviderStyle.short("openai-codex") == "O")
        #expect(ProviderStyle.short("openai") == "O")
        #expect(ProviderStyle.short("anthropic") == "A")
        #expect(ProviderStyle.title("google-antigravity") == "Gemini")
        #expect(ProviderStyle.short("google-antigravity") == "G")
    }

    @Test func tooltipUsesOverallLimitForSummarizedProviders() throws {
        let raw = Data(
            #"""
            {"generatedAt":1,"reports":[{"provider":"opencode-go","fetchedAt":1,"limits":[
              {"id":"opencode-go:5h","label":"5 Hour limit","window":{"id":"5h","label":"5 Hour","durationMs":18000000},"amount":{"remainingFraction":1},"status":"ok"},
              {"id":"opencode-go:monthly","label":"Monthly limit","window":{"id":"monthly","label":"Monthly"},"amount":{"remainingFraction":0.42},"status":"ok"}
            ]}]}
            """#.utf8
        )
        let snapshot = try UsageSnapshot.decode(raw)
        let tip = Format.tooltip(for: snapshot)
        #expect(tip == "Opencode GO: Overall 42%")
    }
}
