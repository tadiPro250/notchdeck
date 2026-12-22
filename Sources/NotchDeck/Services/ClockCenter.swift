import AppKit
import SwiftUI

struct Alarm: Codable, Identifiable, Equatable {
    var id = UUID()
    var hour: Int
    var minute: Int
    var label: String
    /// Weekdays it repeats on, 1 = Sunday … 7 = Saturday. Empty: rings once.
    var repeatDays: Set<Int> = []
    var enabled = true
    var snoozedUntil: Date?

    var timeText: String {
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        let date = Calendar.current.date(from: components) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    var repeatText: String {
        if repeatDays.isEmpty { return "Once" }
        if repeatDays.count == 7 { return "Every day" }
        if repeatDays == [2, 3, 4, 5, 6] { return "Weekdays" }
        if repeatDays == [1, 7] { return "Weekends" }
        let symbols = Calendar.current.shortWeekdaySymbols
        return repeatDays.sorted().map { symbols[$0 - 1] }.joined(separator: " ")
    }

    /// The next moment this alarm rings, after `date`.
    func nextFire(after date: Date) -> Date? {
        guard enabled else { return nil }
        if let snoozedUntil, snoozedUntil > date { return snoozedUntil }
        let calendar = Calendar.current
        for offset in 0..<8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)),
                  let fire = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day),
                  fire > date else { continue }
            if repeatDays.isEmpty || repeatDays.contains(calendar.component(.weekday, from: fire)) { return fire }
        }
        return nil
    }

    /// How late an alarm may still ring: the Mac woke up just after it, or something else was
    /// ringing at the time. Older than this and it's history.
    static let grace: TimeInterval = 15 * 60

    /// Whether it should ring now. `handled` is when it was last dealt with (rang, was switched
    /// on, or the app started): anything up to then doesn't count.
    func isDue(at now: Date, handled: Date) -> Bool {
        guard enabled else { return false }
        if let snoozedUntil { return snoozedUntil <= now && now.timeIntervalSince(snoozedUntil) < Self.grace }
        guard let fire = nextFire(after: max(handled, now.addingTimeInterval(-Self.grace))) else { return false }
        return fire <= now
    }

    /// A snooze that ran out while the app was closed or the Mac asleep, too long ago to ring.
    func hasStaleSnooze(at now: Date) -> Bool {
        snoozedUntil.map { now.timeIntervalSince($0) >= Self.grace } ?? false
    }
}

/// Something ringing right now: an alarm, or a timer that ran out.
struct Ringing: Equatable {
    enum Kind: Equatable {
        case alarm(Alarm)
        case timer
    }

    var kind: Kind
    var startedAt = Date()

    var title: String {
        switch kind {
        case .alarm(let alarm): alarm.label.isEmpty ? "Alarm" : alarm.label
        case .timer: "Timer done"
        }
    }

    var detail: String {
        switch kind {
        case .alarm(let alarm): alarm.timeText
        case .timer: "Time's up"
        }
    }

    var symbol: String {
        switch kind {
        case .alarm: "alarm.fill"
        case .timer: "timer"
        }
    }
}

/// Alarms, the countdown timer and the stopwatch. Everything here shows in the notch.
final class ClockCenter: ObservableObject {
    @Published var alarms: [Alarm] { didSet { saveAlarms() } }
    @Published private(set) var ringing: Ringing?

    // Stopwatch
    @Published private(set) var stopwatchStart: Date?
    @Published private(set) var stopwatchAccumulated: TimeInterval = 0
    @Published private(set) var laps: [TimeInterval] = []

    let timer: FocusTimer
    private let settings: AppSettings
    private var ticker: Timer?
    private var sound: NSSound?
    private var autoStop: DispatchWorkItem?
    private let defaultsKey = "clock.alarms"
    private let persists: Bool

    init(timer: FocusTimer, settings: AppSettings, live: Bool = true) {
        self.timer = timer
        self.settings = settings
        self.persists = live
        if live, let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([Alarm].self, from: data) {
            alarms = saved
        } else {
            alarms = []
        }
        guard live else { return }
        timer.onFinish = { [weak self] in self?.ring(.timer) }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(ticker!, forMode: .common)
    }

    // MARK: Alarms

    func addAlarm(hour: Int, minute: Int, label: String, repeatDays: Set<Int>) {
        let alarm = Alarm(hour: hour, minute: minute, label: label, repeatDays: repeatDays)
        handled[alarm.id] = Date()
        alarms.append(alarm)
        alarms.sort { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
    }

    func toggle(_ alarm: Alarm) {
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        handled[alarm.id] = Date()
        alarms[index].enabled.toggle()
        alarms[index].snoozedUntil = nil
    }

    func delete(_ alarm: Alarm) {
        alarms.removeAll { $0.id == alarm.id }
        handled[alarm.id] = nil
    }

    var nextAlarm: (alarm: Alarm, date: Date)? {
        let now = Date()
        return alarms.compactMap { alarm in alarm.nextFire(after: now).map { (alarm, $0) } }
            .min { $0.1 < $1.1 }
    }

    // MARK: Ringing

    func ring(_ kind: Ringing.Kind) {
        // Something else takes over the card: finish with the alarm that had it first.
        settle()
        ringing = Ringing(kind: kind)
        sound?.stop()
        let name = settings.alarmSound
        sound = NSSound(named: NSSound.Name(name)) ?? NSSound(named: "Glass")
        sound?.loops = true
        sound?.play()
        // Don't ring forever if nobody is at the Mac.
        autoStop?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stopRinging() }
        autoStop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5 * 60, execute: work)
    }

    func snooze() {
        guard let ringing else { return }
        if case .alarm(let alarm) = ringing.kind, let index = alarms.firstIndex(where: { $0.id == alarm.id }) {
            alarms[index].snoozedUntil = Date().addingTimeInterval(Double(settings.snoozeMinutes) * 60)
        } else if case .timer = ringing.kind {
            timer.start(minutes: Double(settings.snoozeMinutes))
        }
        silence()
    }

    func stopRinging() {
        guard ringing != nil else { return }
        settle()
        silence()
    }

    /// The ringing alarm has rung: a one-off one switches itself off.
    private func settle() {
        guard case .alarm(let alarm)? = ringing?.kind,
              let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        alarms[index].snoozedUntil = nil
        if alarms[index].repeatDays.isEmpty { alarms[index].enabled = false }
    }

    private func silence() {
        sound?.stop()
        sound = nil
        autoStop?.cancel()
        ringing = nil
    }

    /// When each alarm was last dealt with; alarms not in here count from when the app started.
    private var handled: [UUID: Date] = [:]
    private let launched = Date()

    private func tick() {
        // One at a time. An alarm that comes due meanwhile rings right after this one.
        guard ringing == nil else { return }
        let now = Date()
        for index in alarms.indices where alarms[index].hasStaleSnooze(at: now) {
            alarms[index].snoozedUntil = nil
            if alarms[index].repeatDays.isEmpty { alarms[index].enabled = false }
        }
        guard let index = alarms.firstIndex(where: { $0.isDue(at: now, handled: handled[$0.id] ?? launched) }) else { return }
        handled[alarms[index].id] = now
        if alarms[index].snoozedUntil != nil { alarms[index].snoozedUntil = nil }
        ring(.alarm(alarms[index]))
    }

    /// `--test-logic`: plays days of clock ticks through the rule.
    static func selfTest() {
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: Date())
        func at(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            let date = calendar.date(byAdding: .day, value: day, to: midnight)!
            return calendar.date(bySettingHour: hour, minute: minute, second: second, of: date)!
        }
        /// The times it rings between two dates, checked every 20 seconds except while asleep.
        func rings(_ alarm: Alarm, from start: Date, to end: Date, asleep: ClosedRange<Date>? = nil) -> [Date] {
            var handled = start, now = start, result: [Date] = []
            while now < end {
                now = now.addingTimeInterval(20)
                if let asleep, asleep.contains(now) { continue }
                if alarm.isDue(at: now, handled: handled) { result.append(now); handled = now }
            }
            return result
        }
        func check(_ name: String, _ passed: Bool) { print("\(SelfTest.mark(passed)) alarm: \(name)") }
        let daily = Alarm(hour: 7, minute: 30, label: "", repeatDays: Set(1...7))
        let days = rings(daily, from: at(0, 6, 0), to: at(3, 9, 0))
        check("a daily alarm rings every day (4 of 4)", days.count == 4)
        check("it rings within its minute", days.allSatisfy { calendar.component(.minute, from: $0) == 30 })
        let weekday = calendar.component(.weekday, from: at(1, 7, 30))
        check("a weekly alarm rings only on its day",
              rings(Alarm(hour: 7, minute: 30, label: "", repeatDays: [weekday]), from: at(0, 6, 0), to: at(6, 9, 0)).count == 1)
        check("asleep through it, awake 5 minutes later: rings on waking",
              rings(daily, from: at(0, 6, 0), to: at(0, 9, 0), asleep: at(0, 7, 0)...at(0, 7, 35)).count == 1)
        check("asleep through it for hours: doesn't ring",
              rings(daily, from: at(0, 6, 0), to: at(0, 12, 0), asleep: at(0, 7, 0)...at(0, 10, 0)).isEmpty)
        check("app started just after it: doesn't ring", rings(daily, from: at(0, 7, 31), to: at(0, 9, 0)).isEmpty)
        var off = daily
        off.enabled = false
        check("switched off: doesn't ring", rings(off, from: at(0, 6, 0), to: at(1, 9, 0)).isEmpty)
        var snoozed = daily
        snoozed.snoozedUntil = at(0, 7, 40)
        check("snoozed: due when the snooze ends, not before",
              !snoozed.isDue(at: at(0, 7, 39), handled: at(0, 7, 30)) && snoozed.isDue(at: at(0, 7, 40), handled: at(0, 7, 30)))
        check("a snooze from yesterday is dropped",
              !snoozed.isDue(at: at(1, 6, 0), handled: at(1, 6, 0)) && snoozed.hasStaleSnooze(at: at(1, 6, 0)))
    }

    // MARK: Stopwatch

    var stopwatchRunning: Bool { stopwatchStart != nil }
    var stopwatchActive: Bool { stopwatchStart != nil || stopwatchAccumulated > 0 }

    func stopwatchElapsed(at date: Date = Date()) -> TimeInterval {
        stopwatchAccumulated + (stopwatchStart.map { date.timeIntervalSince($0) } ?? 0)
    }

    func toggleStopwatch() {
        if let start = stopwatchStart {
            stopwatchAccumulated += Date().timeIntervalSince(start)
            stopwatchStart = nil
        } else {
            stopwatchStart = Date()
        }
    }

    func lap() {
        guard stopwatchRunning else { return }
        laps.insert(stopwatchElapsed(), at: 0)
    }

    func resetStopwatch() {
        stopwatchStart = nil
        stopwatchAccumulated = 0
        laps = []
    }

    func showPreview(stopwatch: TimeInterval) {
        stopwatchStart = Date().addingTimeInterval(-stopwatch)
    }

    func showPreview(ringing: Ringing) {
        self.ringing = ringing
    }

    static func stopwatchText(_ seconds: TimeInterval, hundredths: Bool = true) -> String {
        let total = Int(seconds)
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        let cs = Int((seconds - Double(total)) * 100)
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return hundredths ? String(format: "%02d:%02d.%02d", m, s, cs) : String(format: "%d:%02d", m, s)
    }

    private func saveAlarms() {
        guard persists, let data = try? JSONEncoder().encode(alarms) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
