import SwiftUI

/// `--test-logic` (with the alarm cases in ClockCenter): small rules that have gone wrong before.
enum LogicTests {
    static func run() {
        func check(_ name: String, _ passed: Bool) { print("\(SelfTest.mark(passed)) \(name)") }
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, hour: Int = 0) -> Date {
            calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: offset, to: today)!)!
        }

        // Colours survive being saved.
        let hexes = ["#FF6FA8", "#1DD1A1", "#54A0FF", "#000000", "#FFFFFF", "#010203"]
        check("colours: hex → colour → hex is the same", hexes.allSatisfy { Color(hex: $0)?.hexString == $0 })

        // Playback position.
        var track = Track(title: "T", artist: "A", album: "", duration: 100, position: 10, isPlaying: true, player: nil,
                          bundleID: nil, appName: "X", artworkURL: nil, fetchedAt: now)
        check("track: 10 s on is 10 s further", track.position(at: now.addingTimeInterval(10)) == 20)
        var later = track
        later.position = 11.6
        later.fetchedAt = now.addingTimeInterval(1.5)
        check("track: a later reading of the same playback isn't news", track.matches(later, at: later.fetchedAt))
        later.position = 40
        check("track: a seek is", !track.matches(later, at: later.fetchedAt))
        later = track
        later.isPlaying = false
        check("track: a pause is", !track.matches(later, at: now))
        track.rate = 1.5
        check("track: at 1.5× it's 15 s further", track.position(at: now.addingTimeInterval(10)) == 25)
        check("track: never past the end", track.position(at: now.addingTimeInterval(1000)) == 100)
        check("times: 59:59, then 1:00:00", Scrubber.clock(3599) == "59:59" && Scrubber.clock(3600) == "1:00:00")
        check("times: an endless stream doesn't crash", Scrubber.clock(.infinity) == "0:00")

        // Lyrics: what's stripped from a title before searching.
        let titles = [("Alive (Deliverance)", "Alive (Deliverance)"), ("Song - Remastered 2011", "Song"),
                      ("Song - 2011 Remaster", "Song"), ("Song (Live at Wembley)", "Song"), ("Song (feat. X)", "Song"),
                      ("Song - Radio Edit", "Song"), ("Moon - Olive Tree", "Moon - Olive Tree"), ("Song - Live", "Song")]
        for (title, expected) in titles {
            let got = LyricsService.cleaned(title)
            check("lyrics: \u{201C}\(title)\u{201D} → \u{201C}\(got)\u{201D}", got == expected)
        }

        // Reminders.
        func reminder(_ due: Date, time: Bool) -> ReminderItem {
            ReminderItem(id: "r", title: "", due: due, listName: "", color: .blue, priority: 0, hasTime: time)
        }
        check("reminders: due today with no time isn't overdue at noon", !reminder(today, time: false).isOverdue(at: day(0, hour: 12)))
        check("reminders: the day after, it is", reminder(today, time: false).isOverdue(at: day(1, hour: 1)))
        check("reminders: due at 9:00 is overdue at noon", reminder(day(0, hour: 9), time: true).isOverdue(at: day(0, hour: 12)))

        // Calendar wording.
        func event(_ start: Date, _ end: Date, allDay: Bool) -> CalendarEvent {
            CalendarEvent(id: "e", title: "", start: start, end: end, isAllDay: allDay, color: .blue, location: nil)
        }
        let trip = event(day(-2), day(3), allDay: true)
        check("calendar: a trip that began two days ago is on today", EventTime.describe(trip) == "All day" && EventTime.short(trip) == "all day")
        check("calendar: a night shift isn't tomorrow",
              !EventTime.describe(event(day(-1, hour: 22), day(0, hour: 6), allDay: false)).contains("Tomorrow"))
        check("calendar: tomorrow is", EventTime.describe(event(day(1, hour: 9), day(1, hour: 10), allDay: false)).hasPrefix("Tomorrow"))

        // Countdown.
        var widget = WidgetItem(kind: .countdown)
        widget.text = "Christmas"
        widget.date = day(-3)
        check("countdown: a preset that's passed moves on to the next", CountdownWidget.target(widget, at: now).map { $0 > now } == true)
        widget.date = today
        check("countdown: on the day it says Today",
              CountdownWidget.left(until: CountdownWidget.target(widget, at: now), at: now).0 == "Today")
        widget.text = "My exam"
        widget.date = day(-3)
        check("countdown: your own date stays put", CountdownWidget.target(widget, at: now) == day(-3))
        check("countdown: the last hour counts minutes",
              CountdownWidget.left(until: now.addingTimeInterval(1800), at: now) == ("30", "minutes to go"))

        // External monitors: brightness replies.
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0xC8, 0x00, 0x64, 0x00, 0x00]
        check("monitor: 100 of 200 is half", ExternalDisplays.brightness(in: reply).map { $0 == (0.5, 200) } == true)
        var refused = reply
        refused[3] = 1
        check("monitor: noise, silence and refusals are ignored",
              [[UInt8](repeating: 0xFF, count: 12), [UInt8](repeating: 0, count: 12), refused]
                  .allSatisfy { ExternalDisplays.brightness(in: $0) == nil })

        // Files dropped on the tray.
        let board = NSPasteboard.withUniqueName()
        board.writeObjects([URL(fileURLWithPath: "/tmp/a b.txt") as NSURL, URL(fileURLWithPath: "/tmp/c.png") as NSURL])
        check("tray: both dropped files are read", DropCatcher.files(on: board).map(\.lastPathComponent) == ["a b.txt", "c.png"])
        board.clearContents()
        board.writeObjects([NSURL(string: "https://example.com")!])
        check("tray: a dropped web link isn't a file", DropCatcher.files(on: board).isEmpty)
        board.releaseGlobally()

        // Black wallpaper while the screen is shared.
        check("sharing: the black lingers a second after a call", ScreenShareGuard.linger(after: 600) == 1)
        check("sharing: a blip leaves no longer than it lasted", ScreenShareGuard.linger(after: 0.02) == 0.02)
        let shared = try? JSONSerialization.jsonObject(with: ScreenShareGuard.state(true, pid: 42)) as? [String: Any]
        func named(_ message: String, user: UInt32 = getuid()) -> Set<String>? {
            CapturingApps.apps(inLogLine: (try? JSONSerialization.data(withJSONObject: ["eventMessage": message, "userID": user])) ?? Data())
        }
        let effect = "com.example.effect", brave = "com.brave.Browser"
        check("sharing: Control Center's log names the capturing apps",
              named("Active activity attributions changed to [\"cam:\(brave)\", \"scr:\(effect)\", \"mic:\(brave)\"]") == [effect]
                && named("Active activity attributions changed to []") == [] && named("Recent activity attributions changed to [\"scr:\(effect)\"]") == nil)
        check("sharing: another user's Control Center doesn't count", named("Active activity attributions changed to []", user: getuid() + 1) == nil)
        check("sharing: an ignored app alone isn't a share", CapturingApps.verdict(for: [effect], ignoring: [effect]) == .ignore
                && CapturingApps.verdict(for: [effect], ignoring: []) == .share)
        check("sharing: an ignored app next to a call is", CapturingApps.verdict(for: [effect, brave], ignoring: [effect]) == .share
                && CapturingApps.verdict(for: [brave], ignoring: [effect]) == .share)
        check("sharing: Pitwall can read it", shared?["sharing"] as? Bool == true && shared?["pid"] as? Int == 42)

        let photo = WallpaperSwitch.wayBack(from: ["ImageFilePath": "/bin/ls", "Placement": "SizeToFit", "ChangePath": "/bin"])
        check("wallpaper: a photo comes back as it was",
              photo?["NewImageFilePath"] as? String == "/bin/ls" && photo?["Placement"] as? String == "SizeToFit" && photo?["ChangePath"] as? String == "/bin")
        let kept: [String: [String: WallpaperSwitch.Look]] = ["built-in": ["1": ["ImageFilePath": "a.jpg"]], "monitor": ["2": ["ImageFilePath": "b.jpg"]]]
        func stand(_ space: String, _ display: String, _ saved: [String: [String: WallpaperSwitch.Look]]) -> String? {
            WallpaperSwitch.substitute(for: space, on: display, in: saved)?["ImageFilePath"] as? String
        }
        check("wallpaper: a Space from an unplugged monitor gets its own picture", stand("2", "built-in", kept) == "b.jpg")
        check("wallpaper: a Space made while sharing gets its neighbour's", stand("3", "monitor", kept) == "b.jpg" && stand("3", "new", kept) == "a.jpg")
        check("wallpaper: with nothing saved, the Mac's default", stand("3", "built-in", [:])?.hasSuffix("DefaultDesktop.heic") == true)
        check("wallpaper: what can't be put back is left alone",
              [[:], ["ImageFilePath": "/gone.jpg"], ["ImageFilePath": "/usr/bin", "Change": "TimeInterval"], ["ImageFilePath": "/usr/bin"],
               ["ImageFilePath": "/System/Library/CoreServices/SystemVersion.plist"]].allSatisfy { WallpaperSwitch.wayBack(from: $0) == nil })

        // The dog, after its screen shrank under it.
        let stretch = DesktopCat.stretch(of: 0...1400, around: 3000, reach: 140)
        check("dog: off the edge of a smaller screen it stays in range", stretch == 1260...1400)
        check("dog: anywhere goes", DesktopCat.stretch(of: 0...1400, around: 700, reach: .greatestFiniteMagnitude) == 0...1400)
    }
}
