import Foundation
import SwiftUI

/// Will this Mac stay awake? Read from `pmset`; `KeepAwakeControl` turns it on and off.
struct KeepAwakeStatus: Equatable {
    enum State: Equatable {
        /// A real `caffeinate` is holding the Mac awake.
        case on
        /// Only Claude is holding it, and only while a chat is working.
        case claudeOnly
        case off
        /// `pmset` couldn't be read: don't claim either way.
        case unknown
    }

    struct Holder: Equatable {
        var pid: Int
        var process: String
        var type: String
        var name: String
        var timeout: Int?
        /// `caffeinate some-job`: it lets go when the job ends (pmset: "asserting on behalf of").
        var forJob = false
    }

    var state: State = .unknown
    /// When the `caffeinate` runs out. Nil means no limit, or not on.
    var ends: Date?
    /// Holding right now, but they can let go at any moment, so they don't count as on.
    var others: [String] = []
    /// `caffeinate -s` alone is ignored on battery.
    var caffeinateIgnoredOnBattery = false
    /// Every `caffeinate` holding an assertion on its own, counted or not: what "Turn off" stops.
    var caffeinatePIDs: [Int] = []
    /// `caffeinate` wrapping a job (the chats' long runs). Never stopped, and not "on": it ends with the job.
    var jobPIDs: [Int] = []
    /// Nil if unknown.
    var onAC: Bool?
    var battery: String?

    static let unknown = KeepAwakeStatus()

    private static let idleTypes: Set<String> = ["PreventUserIdleSystemSleep", "NoIdleSleepAssertion"]
    private static let systemType = "PreventSystemSleep"
    private static let friendlyNames = ["sharingd": "Handoff", "powerd": "the display being on"]

    /// Parses `pmset -g assertions` and `pmset -g batt`.
    static func parse(assertions: String, power: String, now: Date = Date()) -> KeepAwakeStatus {
        var status = KeepAwakeStatus()
        if power.contains("'AC Power'") { status.onAC = true }
        if power.contains("'Battery Power'") { status.onAC = false }
        if let m = power.firstMatch(of: #/(\d+)%; ([^;]+);/#) { status.battery = "\(m.1)% \(m.2)" }
        guard assertions.contains("Assertion status") else { return status }

        let holders = parseHolders(assertions).filter { idleTypes.contains($0.type) || $0.type == systemType }
        let caffeinate = holders.filter { $0.process == "caffeinate" && !$0.forJob }
        let jobs = holders.filter { $0.process == "caffeinate" && $0.forJob }
        // Power management only honours PreventSystemSleep on AC.
        let working = caffeinate.filter { idleTypes.contains($0.type) || status.onAC != false }
        let claude = holders.filter { $0.process.hasPrefix("Claude") }

        status.caffeinateIgnoredOnBattery = !caffeinate.isEmpty && working.isEmpty
        status.caffeinatePIDs = Array(Set(caffeinate.map(\.pid))).sorted()
        status.jobPIDs = Array(Set(jobs.map(\.pid))).sorted()
        var seen = Set<String>()
        status.others = holders
            .filter { $0.process != "caffeinate" && !$0.process.hasPrefix("Claude") }
            .map { friendlyNames[$0.process] ?? $0.process }
            .filter { seen.insert($0).inserted }

        if !working.isEmpty {
            status.state = .on
            let timeouts = working.map(\.timeout)
            if !timeouts.contains(where: { $0 == nil }), let longest = timeouts.compactMap({ $0 }).max() {
                status.ends = now.addingTimeInterval(TimeInterval(longest))
            }
        } else {
            status.state = claude.isEmpty && jobs.isEmpty ? .off : .claudeOnly
        }
        return status
    }

    private static func parseHolders(_ text: String) -> [Holder] {
        var holders: [Holder] = []
        for line in text.components(separatedBy: .newlines) {
            if let m = line.firstMatch(of: #/^\s*pid (\d+)\((.+?)\): \[[^\]]*\] \S+ (\S+) named: "(.*)"/#) {
                holders.append(Holder(pid: Int(m.1) ?? 0, process: String(m.2), type: String(m.3), name: String(m.4)))
            } else if !holders.isEmpty, let m = line.firstMatch(of: #/Timeout will fire in (\d+) secs/#) {
                holders[holders.count - 1].timeout = Int(m.1)
            } else if !holders.isEmpty, line.contains("asserting on behalf of") {
                holders[holders.count - 1].forJob = true
            }
        }
        return holders
    }

    func timeLeft(_ now: Date = Date()) -> String? {
        ends.map { Fmt.hm(max(0, $0.timeIntervalSince(now))) }
    }
}

/// Turns keep-awake on and off with a real `caffeinate`, the same thing the chats run by hand.
enum KeepAwakeControl {
    static let changed = Notification.Name("GNotchKeepAwakeChanged")
    static let choices: [(short: String, long: String, hours: Int?)] = [
        ("2 h", "For 2 hours", 2), ("6 h", "For 6 hours", 6), ("10 h", "For 10 hours", 10),
        ("No limit", "Until I turn it off", nil),
    ]
    /// What a click on the cup turns on.
    static let clickHours = 10
    /// Kept so Foundation reaps them when they end.
    @MainActor private static var running: [Process] = []

    /// Starts `caffeinate -is` (no idle sleep; no system sleep while on AC), after stopping the ones
    /// in `replacing`. It isn't tied to GNotch: it keeps going if GNotch quits or is reinstalled.
    @MainActor @discardableResult
    static func start(hours: Int?, replacing pids: [Int]) -> Bool {
        start(seconds: hours.map { $0 * 3600 }, replacing: pids)
    }

    @MainActor @discardableResult
    static func start(seconds: Int?, replacing pids: [Int]) -> Bool {
        stop(pids, notify: false)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-is"] + (seconds.map { ["-t", String(max(60, $0))] } ?? [])
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { ended in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { running.removeAll { $0 === ended } }
                NotificationCenter.default.post(name: changed, object: nil)
            }
        }
        guard (try? p.run()) != nil else { return false }
        running.append(p)
        notifySoon()
        return true
    }

    /// Stops these `caffeinate` processes. Anything else is left alone. The ones wrapping a job
    /// (`caffeinate -i some-job`, the chats' long runs) are never in the list: see `jobPIDs`.
    @MainActor
    static func stop(_ pids: [Int], notify: Bool = true) {
        for pid in pids where name(of: pid) == "caffeinate" { kill(pid_t(pid), SIGTERM) }
        if notify { notifySoon() }
    }

    /// The cup's click: off if a `caffeinate` GNotch can stop is on, otherwise on for `clickHours`.
    @MainActor
    static func toggle(_ status: KeepAwakeStatus) {
        if status.state == .on, !status.caffeinatePIDs.isEmpty {
            stop(status.caffeinatePIDs)
            KeepAwakeSchedule.markHandled()
        } else {
            start(hours: clickHours, replacing: status.caffeinatePIDs)
        }
    }

    /// pmset shows the change a moment later.
    private static func notifySoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    static func name(of pid: Int) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid_t(pid), &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }
}

/// Reads the status only while the notch is open, every 30 s. Collapsed, it costs nothing.
@MainActor
final class KeepAwakeMonitor: ObservableObject {
    @Published private(set) var status = SnapshotHints.keepAwake ?? .unknown
    private var timer: Timer?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: KeepAwakeControl.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, SnapshotHints.keepAwake == nil else { return }
                self.refresh()
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        guard SnapshotHints.keepAwake == nil, timer == nil else { return }
        refresh()
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let new = Self.readNow()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.status = new }
            }
        }
    }

    nonisolated static func readNow() -> KeepAwakeStatus {
        guard let assertions = pmset("assertions") else { return .unknown }
        return KeepAwakeStatus.parse(assertions: assertions, power: pmset("batt") ?? "")
    }

    nonisolated private static func pmset(_ what: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", what]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// The cup in the top band: on, off, and the time left if there's room.
struct KeepAwakeBadge: View {
    @ObservedObject var monitor: KeepAwakeMonitor
    @Binding var hovering: Bool
    @Binding var tapped: Bool

    private var status: KeepAwakeStatus { monitor.status }

    private var tint: Color {
        switch status.state {
        case .on: return Heat.base
        case .claudeOnly, .off, .unknown: return .secondary
        }
    }

    private var short: String {
        switch status.state {
        case .on: return "On"
        case .claudeOnly, .off: return "Off"
        case .unknown: return "?"
        }
    }

    private var long: String {
        if status.state == .on, let left = status.timeLeft() { return "On \(left)" }
        return short
    }

    private func row(_ label: String?) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "cup.and.saucer.fill").font(.system(size: 10))
            if let label {
                Text(label).font(.system(size: 10.5, weight: .bold)).monospacedDigit().fixedSize()
            }
        }
    }

    var body: some View {
        Button {
            KeepAwakeControl.toggle(monitor.status)
        } label: {
            ViewThatFits(in: .horizontal) {
                row(long)
                row(short)
                row(nil)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 3)
            .frame(minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            ForEach(KeepAwakeControl.choices, id: \.short) { c in
                Button("On " + c.long.lowercased()) { KeepAwakeControl.start(hours: c.hours, replacing: monitor.status.caffeinatePIDs) }
            }
            Button("Turn off") {
                KeepAwakeControl.stop(monitor.status.caffeinatePIDs)
                KeepAwakeSchedule.markHandled()
            }
            .disabled(monitor.status.caffeinatePIDs.isEmpty)
            Divider()
            Toggle("Schedule: \(KeepAwakeSchedule.label)", isOn: Binding(
                get: { KeepAwakeSchedule.enabled },
                set: { on in
                    KeepAwakeSchedule.enabled = on
                    if on { KeepAwakeSchedule.check() }
                    monitor.refresh()
                }))
        }
        .onHover { hovering = $0 }
        .onAppear { monitor.start() }
        .onDisappear {
            monitor.stop()
            hovering = false
            tapped = false
        }
        .accessibilityLabel("Keep awake: \(long)")
    }
}

/// What the cup means, on hover or tap: read at a glance from colour, not sentences
/// (smaller, shorter, never taller than the notch). Tapped, it also turns keep-awake on and off.
/// Every state has the same rows, so the card keeps its size when it turns on or off.
struct KeepAwakeCard: View {
    let status: KeepAwakeStatus
    var interactive = false
    var now = Date()
    var onStart: (Int?) -> Void = { _ in }
    var onStop: () -> Void = {}

    static let green = Heat.base
    static let blue = Color(red: 0.40, green: 0.63, blue: 1.0)
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.25)

    private var isOn: Bool { status.state == .on }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            stateRow
            scheduleRow
            if interactive {
                controls
            } else {
                Text("Click: on \(KeepAwakeControl.clickHours) h · right-click: more")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .padding(10)
        .frame(width: 270, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder((isOn ? Self.green : Color.white).opacity(isOn ? 0.45 : 0.15)))
        .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
        // Turning it on or off changes colours and words, never the size: no springy resize.
        .transaction { $0.animation = nil }
    }

    // MARK: Rows

    /// ON with the time left, or OFF, plus the power source.
    private var stateRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "cup.and.saucer.fill").font(.system(size: 11))
                Text(stateWord).font(.system(size: 12, weight: .heavy))
            }
            .foregroundStyle(isOn ? .black : .white.opacity(0.85))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(isOn ? Self.green : Color.white.opacity(0.14)))
            Text(stateDetail)
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundStyle(isOn ? Self.green : .secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            power
        }
    }

    private var stateWord: String {
        switch status.state {
        case .on: return "ON"
        case .claudeOnly, .off: return "OFF"
        case .unknown: return "?"
        }
    }

    /// "7h 12m" when on with a limit, "∞" with none, "chat only" when only a working chat holds it.
    private var stateDetail: String {
        switch status.state {
        case .on: return status.timeLeft(now) ?? "∞"
        case .claudeOnly: return "chat only"
        case .off, .unknown: return ""
        }
    }

    /// Plug in green on AC; battery in orange, since phone control wants the charger in.
    private var power: some View {
        let ac = status.onAC
        let level = status.battery?.split(separator: " ").first.map(String.init)
        let warn = ac == false || status.caffeinateIgnoredOnBattery
        return HStack(spacing: 3) {
            Image(systemName: ac == true ? "powerplug.fill" : ac == false ? "battery.50" : "questionmark")
                .font(.system(size: 10))
            if let level { Text(level).font(.system(size: 10.5, weight: .semibold)).monospacedDigit() }
            if status.caffeinateIgnoredOnBattery {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
            }
        }
        .foregroundStyle(warn ? Self.orange : ac == true ? Self.green.opacity(0.9) : .secondary)
        .help(status.caffeinateIgnoredOnBattery ? "caffeinate -s alone is ignored on battery" : (status.battery ?? ""))
    }

    /// The week at a glance (scheduled days in blue, today ringed) and one blue callout: when it comes on next.
    private var scheduleRow: some View {
        let callout = KeepAwakeSchedule.callout(status: status, now: now)
        let cal = Calendar.current
        let today = cal.component(.weekday, from: now)
        let enabled = KeepAwakeSchedule.enabled
        return HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { day in
                    let scheduled = KeepAwakeSchedule.weekdays.contains(day)
                    Text(cal.veryShortWeekdaySymbols[day - 1])
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 14, height: 15)
                        .foregroundStyle(scheduled && enabled ? .black : .white.opacity(0.45))
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(scheduled ? Self.blue.opacity(enabled ? 1 : 0.25) : Color.white.opacity(0.07)))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(day == today ? Color.white : .clear, lineWidth: 1.2))
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 3) {
                Image(systemName: callout.active ? "clock.fill" : "clock").font(.system(size: 9.5))
                Text(callout.active ? "auto " + callout.text : callout.text).font(.system(size: 10.5, weight: .semibold)).monospacedDigit().lineLimit(1).fixedSize()
            }
            .foregroundStyle(callout.active ? Self.blue : .secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(Self.blue.opacity(callout.active ? 0.18 : 0.06)))
        }
        .help("Schedule: \(KeepAwakeSchedule.label)")
    }

    /// One row: 2 h · 6 h · 10 h · ∞ · Off. Off is always there, dimmed when there's nothing to stop.
    private var controls: some View {
        HStack(spacing: 4) {
            ForEach(KeepAwakeControl.choices, id: \.short) { c in
                pill(c.hours == nil ? "∞" : c.short, fill: Self.green.opacity(0.22), text: Self.green) { onStart(c.hours) }
            }
            Spacer(minLength: 2)
            pill("Off", fill: Color.white.opacity(0.12), text: .white) { if !status.caffeinatePIDs.isEmpty { onStop() } }
                .opacity(status.caffeinatePIDs.isEmpty ? 0.35 : 1)
        }
    }

    private func pill(_ title: String, fill: Color, text: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(text)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Keep-awake on a timetable: Fri, Sat and Sun 13:00–23:00, for days when the Mac is driven
/// remotely from a phone. GNotch checks every minute; inside the window it
/// starts a `caffeinate` that ends with the window. Turning it off by hand inside a window is
/// respected until the next one. The Mac has to be awake when the window starts: if it already
/// slept, it catches up as soon as it wakes.
enum KeepAwakeSchedule {
    /// Calendar weekdays: 1 = Sunday … 7 = Saturday.
    static let weekdays: [Int] = [6, 7, 1]
    static let startMinute = 13 * 60
    static let endMinute = 23 * 60
    static let label = "Fri, Sat, Sun 13:00–23:00"

    private static let enabledKey = "keepAwakeScheduleOn"
    private static let handledKey = "keepAwakeScheduleHandled"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// The end of the window `now` is in, or nil outside every window.
    static func windowEnd(at now: Date, calendar: Calendar = .current) -> Date? {
        let day = calendar.component(.weekday, from: now)
        guard weekdays.contains(day) else { return nil }
        let start = calendar.startOfDay(for: now)
        let minute = Int(now.timeIntervalSince(start) / 60)
        guard minute >= startMinute, minute < endMinute else { return nil }
        return calendar.date(byAdding: .minute, value: endMinute, to: start)
    }

    /// The next window's start after `now` (today's if it hasn't started yet).
    static func nextStart(after now: Date, calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        for offset in 0..<8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  weekdays.contains(calendar.component(.weekday, from: day)),
                  let start = calendar.date(byAdding: .minute, value: startMinute, to: day), start > now else { continue }
            return start
        }
        return nil
    }

    /// What the schedule should do now: start a `caffeinate` for this many seconds, or nothing.
    /// Pure, so the check can test it.
    static func secondsToStart(now: Date, status: KeepAwakeStatus, handledEnd: Date?, enabled: Bool) -> Int? {
        guard enabled, let end = windowEnd(at: now), handledEnd != end else { return nil }
        if status.state == .on, status.ends == nil || status.ends! >= end.addingTimeInterval(-60) { return nil }
        return Int(end.timeIntervalSince(now))
    }

    static var handledEnd: Date? { UserDefaults.standard.object(forKey: handledKey) as? Date }

    /// One line on what the schedule will do, next to the current state.
    static func summary(status: KeepAwakeStatus, now: Date = Date()) -> String {
        guard enabled else { return "Schedule \(label): off" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE HH:mm"
        if let end = windowEnd(at: now) {
            if handledEnd == end, status.state != .on {
                return "Schedule \(label): you turned it off, back \(nextStart(after: now).map { f.string(from: $0) } ?? "next window")"
            }
            return "Schedule \(label): keeps it on until \(f.string(from: end))"
        }
        guard let next = nextStart(after: now) else { return "Schedule \(label)" }
        if status.state == .on, status.ends == nil || status.ends! > next {
            if let windowEnd = windowEnd(at: next), status.ends == nil || status.ends! >= windowEnd {
                return "Schedule \(label): next \(f.string(from: next)), already covered"
            }
            return "Schedule \(label): from \(f.string(from: next)) it stays on until 23:00"
        }
        return "Schedule \(label): next \(f.string(from: next))"
    }

    /// The card's blue callout: a few words and whether the schedule is doing anything.
    /// "until 23:00" inside a window, "Sat 13:00" for the next one, "skipped · Sat 13:00" after a
    /// hand turn-off in a window, "auto off" when the schedule is off.
    static func callout(status: KeepAwakeStatus, now: Date = Date(), enabled: Bool? = nil,
                        handled: Date? = nil, calendar: Calendar = .current) -> (text: String, active: Bool) {
        guard enabled ?? self.enabled else { return ("auto off", false) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "HH:mm"
        let day = DateFormatter()
        day.locale = f.locale
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "EEE HH:mm"
        if let end = windowEnd(at: now, calendar: calendar) {
            if (handled ?? handledEnd) == end, status.state != .on {
                return ("skipped · " + (nextStart(after: end, calendar: calendar).map { day.string(from: $0) } ?? "next"), false)
            }
            return ("until \(f.string(from: end))", true)
        }
        guard let next = nextStart(after: now, calendar: calendar) else { return ("auto", false) }
        let sameDay = calendar.isDate(next, inSameDayAs: now)
        return ((sameDay ? "today " + f.string(from: next) : day.string(from: next)), true)
    }

    /// Called by the click that turns it off: this window stays off.
    static func markHandled(now: Date = Date()) {
        if let end = windowEnd(at: now) { UserDefaults.standard.set(end, forKey: handledKey) }
    }

    @MainActor private static var timer: Timer?

    @MainActor
    static func startChecking() {
        guard timer == nil, SnapshotHints.keepAwake == nil else { return }
        check()
        let t = Timer(timeInterval: 60, repeats: true) { _ in MainActor.assumeIsolated { check() } }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @MainActor
    static func check(now: Date = Date()) {
        guard enabled, let end = windowEnd(at: now) else { return }
        let handled = UserDefaults.standard.object(forKey: handledKey) as? Date
        guard handled != end else { return }
        let status = KeepAwakeMonitor.readNow()
        if let seconds = secondsToStart(now: now, status: status, handledEnd: handled, enabled: true) {
            KeepAwakeControl.start(seconds: seconds, replacing: [])
        }
        UserDefaults.standard.set(end, forKey: handledKey)
    }
}
