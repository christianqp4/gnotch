import EventKit
import Foundation

// Default answers: a question that can be undone carries the recommended answer and
// the day it applies. Until then the card counts the days down; on that day, if nobody has answered,
// GNotch saves the recommendation as the answer, marked `"auto": true`, so whoever reads the file can
// tell it was applied automatically. The evening before, an Apple Reminder lists what applies tomorrow, so it reaches the iPhone.
//
// In questions.json:   "default": "yes",  "autoOn": "2026-11-26"
// Both are needed; a chat sets them only on questions that can be undone (never to delete, publish,
// spend or write to someone). `autoOn` is explicit so that adding a default to an old question never
// makes it apply at once. Once `"auto"` is in an entry, GNotch never applies it again, even if a chat
// clears the answer to undo it.

extension Question {
    /// The default as a stored answer value, if it matches one of the buttons.
    var defaultValue: String? {
        guard let raw = defaultRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let key = raw.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        switch kind {
        case .yesno:
            if ["yes", "si", "y", "s"].contains(key) { return "yes" }
            if ["no", "n"].contains(key) { return "no" }
            return nil
        case .choice:
            return options.first { $0.lowercased().folding(options: .diacriticInsensitive, locale: nil) == key }
        case .text:
            return nil
        }
    }

    /// The button label for the default ("Sí", or the option).
    var defaultLabel: String? {
        guard let v = defaultValue else { return nil }
        return choices.first { $0.value == v }?.label
    }
}

enum DefaultAnswers {
    static func day(_ text: String?, calendar cal: Calendar = .current) -> Date? {
        guard let text, text.count >= 10 else { return nil }
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(text.prefix(10))).map { cal.startOfDay(for: $0) }
    }

    /// Whole days until the default applies (0 = today, negative = overdue). Nil when the question has no
    /// countdown: answered, already applied once, no valid default, or no `autoOn`.
    static func daysLeft(_ q: Question, now: Date = Date(), calendar cal: Calendar = .current) -> Int? {
        guard q.isOpen, !q.autoApplied, q.defaultValue != nil, let on = day(q.autoOn, calendar: cal) else { return nil }
        return cal.dateComponents([.day], from: cal.startOfDay(for: now), to: on).day
    }

    static func isDue(_ q: Question, now: Date = Date(), calendar cal: Calendar = .current) -> Bool {
        (daysLeft(q, now: now, calendar: cal) ?? 1) <= 0
    }

    /// The countdown on the card: "Sí in 3 days", "Sí tomorrow", "Sí today".
    static func countdown(_ q: Question, now: Date = Date(), calendar cal: Calendar = .current) -> String? {
        guard let n = daysLeft(q, now: now, calendar: cal), let label = q.defaultLabel else { return nil }
        let when = n <= 0 ? "today" : (n == 1 ? "tomorrow" : "in \(n) days")
        return "\(label) \(when)"
    }

    /// Open questions whose default applies tomorrow, in file order.
    static func dueTomorrow(_ questions: [Question], now: Date = Date(), calendar cal: Calendar = .current) -> [Question] {
        questions.filter { daysLeft($0, now: now, calendar: cal) == 1 }
    }

    /// The Apple Reminder's title and notes for tomorrow's list.
    static func reminderContent(_ due: [Question]) -> (title: String, notes: String) {
        let title = due.count == 1 ? "Mañana se aplica 1 respuesta de GNotch"
                                   : "Mañana se aplican \(due.count) respuestas de GNotch"
        let lines = due.map { q -> String in
            let text = q.text.replacingOccurrences(of: "\n", with: " ")
            let short = text.count > 90 ? String(text.prefix(89)) + "…" : text
            return "\(q.id) · \(q.defaultLabel ?? "?") · \(short)"
        }
        let notes = lines.joined(separator: "\n")
            + "\n\nSi no contestas, se guarda lo recomendado. Para cambiar alguna, contéstala en GNotch (⌃⌥Q) o dilo en el cierre."
        return (title, notes)
    }
}

// MARK: - The evening Apple Reminder

/// One Apple Reminder a day, in the default Reminders list, listing what applies tomorrow; due at the
/// night's "close the day" time so it reaches the iPhone. Updated if the list changes during the day,
/// marked done if it empties. Never after midnight: past 23:45 it's saved without an alert.
@MainActor
final class DefaultsReminder {
    private var store: EKEventStore?
    private var asking = false
    private static let key = "defaultsReminder" // [day, calendarItemIdentifier, ids joined by ","]

    private var hasAccess: Bool {
        let s = EKEventStore.authorizationStatus(for: .reminder)
        return s == .fullAccess || s == .authorized
    }

    /// Cheap unless today's list differs from the one already in Reminders.
    func sync(questions: [Question], closeAt: Date?, now: Date = Date()) {
        guard QuietNotifier.available else { return } // bare builds and snapshots
        let cal = Calendar.current
        let due = DefaultAnswers.dueTomorrow(questions, now: now, calendar: cal)
        let today = Self.dayKey(now)
        let ids = due.map(\.id).joined(separator: ",")
        let saved = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        let savedToday = saved.count == 3 && saved[0] == today
        if savedToday, saved[2] == ids { return }
        if !savedToday, due.isEmpty { return }

        guard hasAccess else {
            // Asked once, when there is first something to remind.
            guard EKEventStore.authorizationStatus(for: .reminder) == .notDetermined, !asking else { return }
            asking = true
            let s = store ?? EKEventStore()
            store = s
            s.requestFullAccessToReminders { _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.asking = false
                        if self.hasAccess { self.sync(questions: questions, closeAt: closeAt, now: Date()) }
                    }
                }
            }
            return
        }
        let s = store ?? EKEventStore()
        store = s

        var reminder: EKReminder?
        if savedToday { reminder = s.calendarItem(withIdentifier: saved[1]) as? EKReminder }
        if due.isEmpty {
            // Everything for tomorrow got answered: the reminder is done.
            if let r = reminder, !r.isCompleted {
                r.isCompleted = true
                try? s.save(r, commit: true)
            }
            UserDefaults.standard.set([today, saved.count == 3 ? saved[1] : "", ""], forKey: Self.key)
            return
        }
        if reminder == nil {
            guard let list = s.defaultCalendarForNewReminders() else { return }
            let r = EKReminder(eventStore: s)
            r.calendar = list
            reminder = r
        }
        guard let r = reminder else { return }
        let content = DefaultAnswers.reminderContent(due)
        r.title = content.title
        r.notes = content.notes
        r.isCompleted = false
        if r.alarms?.isEmpty ?? true {
            let latest = cal.date(bySettingHour: 23, minute: 45, second: 0, of: now) ?? now
            var at = closeAt ?? cal.date(bySettingHour: 21, minute: 30, second: 0, of: now) ?? now
            if at < now { at = now.addingTimeInterval(120) }
            if at <= latest {
                r.dueDateComponents = cal.dateComponents([.year, .month, .day, .hour, .minute], from: at)
                r.addAlarm(EKAlarm(absoluteDate: at))
            }
        }
        do {
            try s.save(r, commit: true)
            UserDefaults.standard.set([today, r.calendarItemIdentifier, ids], forKey: Self.key)
        } catch {
            NSLog("GNotch: couldn't save the defaults reminder: \(error.localizedDescription)")
        }
    }

    private static func dayKey(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}
