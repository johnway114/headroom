import EventKit
import Foundation
import HeadroomCore

@MainActor
final class CalendarResetSync {
    private struct Record: Codable {
        var identifier: String
        var date: Date
    }

    private struct State: Codable {
        var owner = UUID().uuidString
        var calendarID: String?
        var records: [String: Record] = [:]
    }

    private enum SyncError: LocalizedError {
        case permission, noSource, readOnly

        var errorDescription: String? {
            switch self {
            case .permission:
                "Allow Headroom full Calendar access in System Settings → Privacy & Security → Calendars."
            case .noSource:
                "No writable calendar account is available. Add a calendar account in Calendar, then try again."
            case .readOnly:
                "The Headroom calendar is read-only. Restore write access in Calendar, then try again."
            }
        }
    }

    private let store = EKEventStore()
    private let defaults: UserDefaults
    private let stateKey = "calendarResetSyncState"
    private var state: State

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: stateKey),
           let saved = try? JSONDecoder().decode(State.self, from: data) {
            state = saved
        } else {
            state = State()
        }
    }

    func requestAccess() async throws {
        if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            guard try await store.requestFullAccessToEvents() else { throw SyncError.permission }
        }
        try requireAccess()
    }

    private func requireAccess() throws {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw SyncError.permission
        }
    }

    private func persist() throws {
        defaults.set(try JSONEncoder().encode(state), forKey: stateKey)
    }

    private func calendar(create: Bool) throws -> EKCalendar? {
        if let id = state.calendarID, let calendar = store.calendar(withIdentifier: id) {
            guard calendar.allowsContentModifications else { throw SyncError.readOnly }
            return calendar
        }
        guard create else { return nil }
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = "Headroom"
        let local = store.sources.first { $0.sourceType == .local }
        guard let source = local ?? store.defaultCalendarForNewEvents?.source else {
            throw SyncError.noSource
        }
        calendar.source = source
        try store.saveCalendar(calendar, commit: true)
        state.calendarID = calendar.calendarIdentifier
        state.records = [:]
        try persist()
        return calendar
    }

    private func marker(for key: String) -> URL {
        var components = URLComponents()
        components.scheme = "headroom-reset"
        components.host = state.owner.lowercased()
        components.queryItems = [URLQueryItem(name: "window", value: key)]
        return components.url!
    }

    /// EventKit can change identifiers after account sync. Search by our private
    /// marker as well, including previously saved dates; never match by title.
    private func managedEvents(in calendar: EKCalendar, dates: [Date]) -> [EKEvent] {
        var events: [String: EKEvent] = [:]
        // Merge overlapping ranges so a dozen quota windows normally need one
        // query, not a dozen identical two-year calendar scans.
        var ranges: [(start: Date, end: Date)] = []
        for date in (dates + [Date()]).sorted() {
            let start = date.addingTimeInterval(-366 * 86_400)
            let end = date.addingTimeInterval(366 * 86_400)
            if let last = ranges.last, start <= last.end,
               end.timeIntervalSince(last.start) < 4 * 365 * 86_400 {
                ranges[ranges.count - 1].end = max(last.end, end)
            } else {
                ranges.append((start, end))
            }
        }
        for range in ranges {
            let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: [calendar])
            for event in store.events(matching: predicate) {
                guard event.url?.scheme == "headroom-reset",
                      event.url?.host == state.owner.lowercased(),
                      let id = event.eventIdentifier else { continue }
                events[id] = event
            }
        }
        for (key, record) in state.records {
            if let event = store.event(withIdentifier: record.identifier),
               event.calendar.calendarIdentifier == calendar.calendarIdentifier,
               event.url == marker(for: key) {
                events[record.identifier] = event
            }
        }
        return Array(events.values)
    }

    func sync(_ plan: CalendarResetPlan) throws {
        try requireAccess()
        guard let calendar = try calendar(create: !plan.entries.isEmpty) else { return }
        let dates = state.records.values.map(\.date) + plan.entries.map(\.date)
        let existing = managedEvents(in: calendar, dates: dates)
        let byMarker = Dictionary(grouping: existing, by: { $0.url! })
        var nextRecords = state.records
        var saved: [(String, EKEvent)] = []
        do {
            for entry in plan.entries {
                let url = marker(for: entry.key)
                let matches = byMarker[url] ?? []
                let preferred = matches.first { $0.eventIdentifier == state.records[entry.key]?.identifier }
                let event = preferred ?? matches.first ?? EKEvent(eventStore: store)
                for duplicate in matches where duplicate !== event {
                    try store.remove(duplicate, span: .thisEvent, commit: false)
                }
                event.calendar = calendar
                event.title = entry.title
                event.startDate = entry.date
                event.endDate = entry.date.addingTimeInterval(5 * 60)
                event.isAllDay = false
                event.availability = .free
                event.alarms = []
                event.url = url
                event.notes = "Managed by Headroom. Updated after successful usage refreshes; the provider determines the reset time."
                try store.save(event, span: .thisEvent, commit: false)
                saved.append((entry.key, event))
            }
            for key in plan.removedKeys {
                for event in byMarker[marker(for: key)] ?? [] {
                    try store.remove(event, span: .thisEvent, commit: false)
                }
                nextRecords.removeValue(forKey: key)
            }
            try store.commit()
            for (key, event) in saved {
                nextRecords[key] = Record(identifier: event.eventIdentifier, date: event.startDate)
            }
            state.records = nextRecords
            try persist()
        } catch {
            store.reset()
            throw error
        }
    }

}
