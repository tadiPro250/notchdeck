import AppKit
import Combine

/// Which apps are capturing the screen, so that the ones you choose to ignore don't turn the
/// wallpaper black: say, one that captures it for a visual effect and shows it to nobody.
///
/// The window server only says that *some* app is capturing. Which one is kept for Apple's own
/// apps, but Control Center logs the list behind its purple dot each time it changes. This reads
/// that with `log stream`, only while an ignored app is open: it's asleep between changes.
final class CapturingApps {
    /// Bundle IDs, from the hidden setting `ignoredCapturers`. Nothing is read when it's empty.
    let ignored: Set<String>

    enum Verdict { case share, ignore, unknown }

    /// Control Center's current list. Empty when nobody is named.
    private(set) var apps: Set<String> = []
    /// Has it changed since the last capture ended? If not, it may be about that one.
    private(set) var isFresh = false
    /// How many lists Control Center has written. A count, not a time, so a clock change can't
    /// make a new list look older than the capture it's about.
    private(set) var changes = 0
    var onChange: (() -> Void)?
    var isListening: Bool { stream != nil }

    var verdict: Verdict { Self.verdict(for: apps, ignoring: ignored) }

    static func verdict(for apps: Set<String>, ignoring ignored: Set<String>) -> Verdict {
        if apps.isEmpty { return .unknown }
        return apps.isSubset(of: ignored) ? .ignore : .share
    }

    /// The apps in one line of the log, or nil when it's about something else.
    static func apps(inLogLine line: Data) -> Set<String>? {
        guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              entry["userID"] as? UInt32 == getuid(), // another user may be logged in too
              let message = entry["eventMessage"] as? String, message.hasPrefix(marker),
              let list = try? JSONSerialization.jsonObject(with: Data(message.dropFirst(marker.count).utf8)) as? [String]
        else { return nil }
        return Set(list.filter { $0.hasPrefix("scr:") }.map { String($0.dropFirst(4)) })
    }

    private static let marker = "Active activity attributions changed to "
    private static let controlCenter = "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter"

    private var stream: Process?
    private var enabled = false
    private var bag = Set<AnyCancellable>()

    init(ignored: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "ignoredCapturers") ?? [])) {
        self.ignored = ignored
        guard !ignored.isEmpty else { return }
        // Apps without a Dock icon don't post the usual launch notification.
        NSWorkspace.shared.publisher(for: \.runningApplications)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &bag)
    }

    func listen(_ on: Bool) {
        enabled = on
        update()
    }

    /// The window server says nobody is capturing any more. Control Center drops the app from its
    /// list a moment later (about 25 ms), or not at all when the app starts again at once.
    func captureEnded() {
        isFresh = false
        ended = Date()
    }

    private var ended = Date.distantPast

    /// Did a capture begin so soon after the last that an unchanged list can be right about it?
    /// Later than that, the line that emptied the list was missed.
    func listCarriesOver(to began: Date) -> Bool { began.timeIntervalSince(ended) < 0.2 }

    private func update() {
        let needed = enabled && ignored.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        if needed, stream == nil { start() }
        if !needed, let stream {
            self.stream = nil
            stream.terminate()
            apps = []
            onChange?()
        }
    }

    private func start() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "ndjson", "--predicate",
                             "processImagePath == \"\(Self.controlCenter)\" AND category == \"sensor-indicators\" AND eventMessage BEGINSWITH \"\(Self.marker)\""]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        var rest = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil } // it ended
            rest.append(data)
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                let found = Self.apps(inLogLine: rest[rest.startIndex..<end])
                rest = Data(rest[(end + 1)...])
                guard let found else { continue }
                DispatchQueue.main.async { if let self, let process, self.stream === process { self.set(found) } }
            }
        }
        // Reading the log takes an admin account. Without it, or if it stops, everything counts as
        // a share again; it's tried once more a little later.
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self, self.stream === process else { return }
                self.stream = nil
                self.apps = []
                self.onChange?()
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.update() }
            }
        }
        do {
            try process.run()
            stream = process
        } catch {
            NSLog("NotchDeck: can't tell which app is capturing: \(error.localizedDescription)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.update() }
        }
    }

    private func set(_ new: Set<String>) {
        guard new != apps || !isFresh else { return }
        apps = new
        isFresh = true
        changes += 1
        onChange?()
    }
}
