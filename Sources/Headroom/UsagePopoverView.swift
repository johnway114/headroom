import AppKit
import HeadroomCore
import SwiftUI

struct UsagePopoverView: View {
    /// The popover's one fixed dimension; its height is whatever the rows need.
    static let width: CGFloat = 312

    @Bindable var store: UsageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
            footer
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Palette.paper)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Headroom")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.ink)
            Spacer()
            Text(statusCaption)
                .font(.system(size: 11))
                .foregroundStyle(Palette.mute)
                .monospacedDigit()
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot = store.snapshot {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(snapshot.groupedProviders) { group in
                    ProviderSection(
                        group: group,
                        now: store.clock
                    )
                }
            }
            if let error = store.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.spent)
                    .padding(.top, 10)
            }
        } else if store.isRefreshing {
            Text("Fetching usage…")
                .font(.system(size: 12))
                .foregroundStyle(Palette.mute)
                .padding(.vertical, 18)
        } else if let error = store.error {
            Text(error)
                .font(.system(size: 12))
                .foregroundStyle(Palette.spent)
                .padding(.vertical, 18)
        } else {
            Text("No usage yet")
                .font(.system(size: 12))
                .foregroundStyle(Palette.mute)
                .padding(.vertical, 18)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Task { await store.refreshAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(store.isRefreshing || store.isReadingGemini ? "Refreshing" : "Refresh")
                .help("Refresh usage, and read Gemini usage with Google's agy CLI")
                .disabled(store.isRefreshing || store.isReadingGemini)
                Spacer(minLength: 0)
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .accessibilityLabel("Quit Headroom")
                .help("Quit Headroom")
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 12) {
                Toggle("Keep awake on power", isOn: stayAwakeBinding)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Prevent idle sleep on external power. For a closed lid, connect a monitor, power, and an external keyboard and mouse; macOS handles closed-display mode.")
                if store.isBundled {
                    Toggle("Open at login", isOn: loginBinding)
                        .toggleStyle(.checkbox)
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Toggle("Read Gemini on open", isOn: readGeminiOnOpenBinding)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Off by default. When on, opening this popover runs Google's agy once to read Gemini usage if the last reading is older than 15 minutes. Otherwise Gemini is read only when you click refresh.")
                Spacer(minLength: 0)
            }
            if let error = store.calendarError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.spent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
        .foregroundStyle(Palette.mute)
        .padding(.top, 12)
    }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { store.openAtLogin },
            set: { store.openAtLogin = $0 }
        )
    }
    private var stayAwakeBinding: Binding<Bool> {
        Binding(
            get: { store.stayAwake },
            set: { store.stayAwake = $0 }
        )
    }
    private var readGeminiOnOpenBinding: Binding<Bool> {
        Binding(
            get: { store.readGeminiOnOpen },
            set: { store.readGeminiOnOpen = $0 }
        )
    }


    private var statusCaption: String {
        if store.isRefreshing || store.isReadingGemini { return "updating" }
        if let snapshot = store.snapshot, snapshot.generatedAt > 0 {
            return Format.age(snapshot.generatedDate, now: store.clock)
        }
        return ""
    }
}

private struct ProviderSection: View {
    let group: ProviderGroup
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(ProviderStyle.title(group.provider).uppercased())
                .font(.system(size: 10, weight: .semibold, design: .default))
                .tracking(0.8)
                .foregroundStyle(Palette.mute)

            if let overall = group.overallLimit {
                LimitRow(limit: overall, now: now)
                    .padding(.top, 2)
                ForEach(group.reports) { report in
                    if let count = report.resetCredits?.availableCount, count > 0 {
                        Text(count == 1 ? "1 saved reset" : "\(count) saved resets")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.mute)
                    }
                }
            } else if group.showsAccountLabels {
                MultiAccountLimits(group: group, now: now)
            } else {
                ForEach(group.reports) { report in
                    if report.awaitingRead == true, let prompt = Format.readingCaption(report, now: now) {
                        Text(prompt)
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.mute)
                    }
                    if let reason = report.unavailableReason {
                        UnavailableRow(
                            title: report.limits.isEmpty ? "Not available" : "Last read failed",
                            reason: reason
                        )
                    }
                    ForEach(report.popoverLimits) { limit in
                        LimitRow(limit: limit, now: now)
                            .opacity(report.stale == true ? 0.5 : 1)
                    }
                    if report.awaitingRead != true, let age = Format.readingCaption(report, now: now) {
                        Text(age)
                            .font(.system(size: 10))
                            .foregroundStyle(report.stale == true ? Palette.spent : Palette.mute)
                    }
                    if let count = report.resetCredits?.availableCount, count > 0 {
                        Text(count == 1 ? "1 saved reset" : "\(count) saved resets")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.mute)
                    }
                }
            }
        }
    }
}

/// Shared window labels keep multiple accounts comparable without stacking sections.
private struct MultiAccountLimits: View {
    let group: ProviderGroup
    let now: Date

    private var windows: [UsageLimit] {
        var seen = Set<String>()
        return group.reports.flatMap(\.popoverLimits).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Remaining")
                        .font(.system(size: 9))
                        .foregroundStyle(Palette.mute)
                        .frame(width: 62, alignment: .leading)
                    ForEach(group.reports) { report in
                        let label = Format.accountLabel(report.metadata) ?? "Account"
                        Text(label)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(width: 103, alignment: .leading)
                            .help(label)
                    }
                }
                ForEach(windows) { window in
                    GridRow(alignment: .center) {
                        Text(Format.limitLabel(window).replacingOccurrences(of: "Claude ", with: ""))
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.mute)
                            .frame(width: 62, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(group.reports) { report in
                            if let limit = report.popoverLimits.first(where: { $0.id == window.id }) {
                                VStack(spacing: 3) {
                                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                                        if let reset = limit.resetsAt {
                                            Text(Format.reset(reset, now: now))
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(Palette.mute)
                                        }
                                        Spacer(minLength: 0)
                                        Text("\(Format.remainingPercent(limit.amount))%")
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .foregroundStyle(limit.isExhausted ? Palette.spent : Palette.ink)
                                    }
                                    RemainingBar(share: limit.remainingShare, spent: limit.isExhausted)
                                }
                                .frame(width: 103)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(Format.accountLabel(report.metadata) ?? "Account"), \(Format.limitLabel(limit))")
                                .accessibilityValue("\(Format.remainingPercent(limit.amount)) percent remaining\(limit.resetsAt.map { ", resets in \(Format.reset($0, now: now))" } ?? "")")
                            } else {
                                Text("—")
                                    .foregroundStyle(Palette.mute)
                                    .frame(width: 103)
                                    .accessibilityLabel("Usage unavailable")
                            }
                        }
                    }
                }
                if group.reports.contains(where: { ($0.resetCredits?.availableCount ?? 0) > 0 }) {
                    GridRow {
                        Text("Saved resets")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.mute)
                        ForEach(group.reports) { report in
                            Text("\(report.resetCredits?.availableCount ?? 0)")
                                .font(.system(size: 10).monospacedDigit())
                                .frame(width: 103, alignment: .trailing)
                        }
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shown when a source cannot be read: never a number that might be wrong.
private struct UnavailableRow: View {
    let title: String
    let reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Palette.ink)
            Text(reason)
                .font(.system(size: 10))
                .foregroundStyle(Palette.mute)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct LimitRow: View {
    let limit: UsageLimit
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Format.limitLabel(limit))
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let reset = limit.resetsAt {
                    Text(Format.reset(reset, now: now))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Palette.mute)
                }
                Text("\(Format.remainingPercent(limit.amount))")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(limit.isExhausted ? Palette.spent : Palette.ink)
                    .frame(width: 28, alignment: .trailing)
            }
            RemainingBar(share: limit.remainingShare, spent: limit.isExhausted)
        }
    }
}


private struct RemainingBar: View {
    let share: Double
    let spent: Bool

    var body: some View {
        Rectangle()
            .fill(Palette.track)
            .frame(height: 2)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(spent ? Palette.spent : Palette.ink.opacity(0.82))
                    .scaleEffect(x: max(0, min(1, share)), y: 1, anchor: .leading)
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

private enum Palette {
    static let paper = Color(nsColor: .windowBackgroundColor)
    static let ink = Color.primary
    static let mute = Color.secondary
    static let track = Color.primary.opacity(0.12)
    static let spent = Color(red: 0.72, green: 0.22, blue: 0.16)
}
