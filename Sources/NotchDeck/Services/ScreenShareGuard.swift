import AppKit
import Combine

/// Turns the wallpaper black while any app shares or records the screen, so it stays private.
/// macOS takes about a quarter of a second to change the real one (`WallpaperSwitch`), and fades
/// it, so a plain black window covers it at once, under the desktop icons. The real change matters
/// where macOS draws the wallpaper itself, such as Mission Control, which no window can cover.
///
/// The same on/off goes into `screen-share.json`, where Pitwall (the Brave new tab) reads it to
/// hide its own wallpaper.
final class ScreenShareGuard {
    private let settings: AppSettings
    private let file: URL
    private let wallpaper: WallpaperSwitch?
    private var covers: [NSWindow] = []
    private var bag = Set<AnyCancellable>()

    /// When the current share began, while there is one.
    private var began: Date?
    private var uncover: DispatchWorkItem?
    private var sharing = false

    /// Some app is capturing the screen. It's a share unless `capturers` says to ignore it.
    private var capturing = false
    private var captureStart = Date.distantPast
    private let capturers = CapturingApps()
    private var wait: DispatchWorkItem?
    /// macOS never named the app: black until all capturing ends.
    private var unnamed = false
    /// The capture began while Control Center wasn't being read (at launch, or with the setting
    /// off): black until a list written after it began says otherwise.
    private var blind = false
    /// How many lists Control Center had written when the current capture began.
    private var listsAtStart = 0

    init(privacy: PrivacyMonitor, settings: AppSettings) {
        self.settings = settings
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchDeck")
        file = folder.appendingPathComponent("screen-share.json")
        wallpaper = WallpaperSwitch(folder: folder)
        publish(false) // clears what a crash may have left
        privacy.$screenRecording.removeDuplicates()
            .sink { [weak self] on in on ? self?.captureBegan() : self?.captureEnded() }
            .store(in: &bag)
        capturers.onChange = { [weak self] in self?.judge() }
        settings.$blackWhenSharing.removeDuplicates()
            .sink { [weak self] on in self?.capturers.listen(on) }
            .store(in: &bag)
        settings.$blackWhenSharing.dropFirst().removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.apply() } }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.apply() }
            .store(in: &bag)
        // A Space made while sharing needs its wallpaper changed too.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in if let self, self.isOn { self.wallpaper?.turnBlack() } }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.quit() }
            .store(in: &bag)
        if !sharing { wallpaper?.restore() } // the same, for the wallpaper
    }

    /// How long the black stays once a share is over: a second, so switching from one window to
    /// another doesn't flash the wallpaper, but no longer than the share itself lasted.
    static func linger(after duration: TimeInterval) -> TimeInterval { min(max(duration, 0), 1) }

    /// What Pitwall reads. With the process ID it can tell when NotchDeck is gone.
    static func state(_ on: Bool, pid: Int32) -> Data { Data("{\"sharing\":\(on),\"pid\":\(pid)}\n".utf8) }

    private func captureBegan() {
        capturing = true
        captureStart = Date()
        listsAtStart = capturers.changes
        if capturers.isListening {
            judge()
        } else {
            blind = true
            shareBegan()
        }
    }

    private func captureEnded() {
        capturing = false
        unnamed = false
        blind = false
        wait?.cancel()
        wait = nil
        capturers.captureEnded()
        shareEnded()
    }

    /// Is this capture a share? macOS names the app about a tenth of a second after it starts.
    private func judge() {
        guard capturing, !unnamed else { return }
        if blind {
            guard capturers.changes > listsAtStart else { return }
            blind = false
        }
        switch capturers.verdict {
        case .share:
            wait?.cancel()
            wait = nil
            shareBegan()
        case .ignore where capturers.isFresh:
            wait?.cancel()
            wait = nil
            shareEnded()
        case .ignore, .unknown:
            uncover?.cancel() // already black, say between two shared windows: stay so until it's clear
            uncover = nil
            guard wait == nil else { return }
            let work = DispatchWorkItem { [weak self] in self?.waitedLongEnough() }
            wait = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    /// No name came. Either the list never changed, because the same app is capturing again, or
    /// macOS doesn't name this one, and then it counts as a share.
    private func waitedLongEnough() {
        wait = nil
        if capturers.verdict == .ignore, capturers.listCarriesOver(to: captureStart) {
            shareEnded()
        } else {
            unnamed = true
            shareBegan()
        }
    }

    private func shareBegan() {
        uncover?.cancel()
        uncover = nil
        if began == nil { began = Date() }
        sharing = true
        apply()
    }

    private func shareEnded() {
        guard let began, uncover == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.uncover = nil
            self?.began = nil
            self?.sharing = false
            self?.apply()
        }
        uncover = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linger(after: Date().timeIntervalSince(began)), execute: work)
    }

    /// What the file says; nil when it couldn't be written.
    private var published: Bool?

    private var isOn: Bool { sharing && settings.blackWhenSharing }

    private func apply() {
        if isOn {
            cover()
            wallpaper?.turnBlack()
        } else {
            wallpaper?.restore()
            removeCovers(by: Date().addingTimeInterval(2))
        }
        if isOn != published { publish(isOn) }
    }

    private func quit() {
        capturers.onChange = nil
        capturers.listen(false)
        publish(false)
        wallpaper?.restoreBeforeQuitting()
    }

    /// One black window per display, on every Space.
    private func cover() {
        let screens = NSScreen.screens
        while covers.count > screens.count { covers.removeLast().orderOut(nil) }
        while covers.count < screens.count { covers.append(Self.makeCover()) }
        for (window, screen) in zip(covers, screens) {
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
        }
    }

    /// Once the real wallpaper is on its way back underneath, or when that takes too long.
    private func removeCovers(by end: Date) {
        guard !isOn, !covers.isEmpty else { return }
        // After a very short capture, black may not even have landed yet.
        if let wallpaper, Date() < end, !wallpaper.isBack || Date().timeIntervalSince(wallpaper.turnedBlackAt) < 0.8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.removeCovers(by: end) }
            return
        }
        covers.forEach { $0.orderOut(nil) }
        covers = []
    }

    private static func makeCover() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.hasShadow = false
        window.ignoresMouseEvents = true // clicks still reach the desktop
        window.animationBehavior = .none
        window.canHide = false
        // Over the wallpaper's own windows (up to desktop + 1), under the desktop icons (+ 20).
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return window
    }

    private func publish(_ on: Bool) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.state(on, pid: getpid()).write(to: file, options: .atomic)
            published = on
        } catch {
            // Pitwall would keep the wrong answer for the whole share (a full disk, say): try again.
            published = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.apply() }
        }
    }
}
