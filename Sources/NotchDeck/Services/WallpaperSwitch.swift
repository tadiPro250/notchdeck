import AppKit

/// Makes the real wallpaper black on every Space, and puts each one back afterwards.
///
/// `NSWorkspace` only reaches the Space in front: start sharing from a full-screen app and the
/// desktop keeps its picture until you're on it, in plain sight. So this uses the older functions
/// in HIServices that name the Space. What was there is saved to disk first, so a crash can't lose it.
final class WallpaperSwitch {
    private typealias CopyFn = @convention(c) (UInt32, Int32, CFString) -> Unmanaged<CFDictionary>?
    private typealias SetFn = @convention(c) (UInt32, CFDictionary, Int32, Int32, CFString) -> Int32
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias SpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    typealias Look = [String: Any]

    private struct Target {
        let display: CGDirectDisplayID
        let displayKey: String
        let space: String
    }

    private let copyLook: CopyFn
    private let setLook: SetFn
    private let connection: ConnectionFn
    private let copySpaces: SpacesFn

    /// Our own black picture, so a black wallpaper you chose yourself is never mistaken for it.
    private let black: URL
    private let file: URL
    /// What to put back: display → Space → its settings.
    private var saved: [String: [String: Look]] = [:]
    private var check: DispatchWorkItem?

    init?(folder: URL) {
        let services = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY)
        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        guard let copy = dlsym(services, "DesktopPictureCopyDisplayForSpace"), let set = dlsym(services, "DesktopPictureSetDisplayForSpace"),
              let main = dlsym(skyLight, "SLSMainConnectionID"), let spaces = dlsym(skyLight, "SLSCopyManagedDisplaySpaces") else { return nil }
        copyLook = unsafeBitCast(copy, to: CopyFn.self)
        setLook = unsafeBitCast(set, to: SetFn.self)
        connection = unsafeBitCast(main, to: ConnectionFn.self)
        copySpaces = unsafeBitCast(spaces, to: SpacesFn.self)
        black = folder.appendingPathComponent("black.png")
        file = folder.appendingPathComponent("wallpaper-before-sharing.plist")
        if let data = try? Data(contentsOf: file),
           let old = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Look]] { saved = old }
    }

    /// Every Space shows something other than our black. (One that doesn't answer may still be black.)
    var isBack: Bool { targets().allSatisfy { target in look(of: target).map { !isOurs($0) } ?? false } }

    /// When black was last asked for. Until it lands, a Space still reports its old picture.
    private(set) var turnedBlackAt = Date.distantPast

    func turnBlack() {
        // A picture may still be on its way back: then what a Space says now is out of date.
        let returning = check != nil
        check?.cancel()
        check = nil
        guard makeBlackPicture() else { return }
        var change: [Target] = []
        for target in targets() {
            guard let now = look(of: target) else { continue }
            if !isOurs(now) {
                guard let back = Self.wayBack(from: now) else { continue } // the cover alone hides it
                saved[target.displayKey, default: [:]][target.space] = back
                change.append(target)
            } else if returning, saved[target.displayKey]?[target.space] != nil {
                change.append(target)
            }
        }
        guard !change.isEmpty, save() else { return }
        turnedBlackAt = Date()
        let look: Look = ["ImageFilePath": black.path, "NewImageFilePath": black.path, "Placement": "Crop", "BackgroundColor": [0, 0, 0]]
        change.forEach { set(look, on: $0) }
    }

    /// Puts every Space back, then checks that it took. Does nothing when there is nothing to put back.
    func restore(tries: Int = 5) {
        check?.cancel()
        check = nil
        guard !saved.isEmpty || !isBack else { return }
        putBack()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.check = nil
            // What was saved is let go only once every Space has answered. Failing that it stays on
            // disk for the next launch, and for a display that's unplugged until it's back.
            if self.isBack {
                Set(self.targets().map(\.displayKey)).forEach { self.saved[$0] = nil }
                _ = self.save()
            } else if tries > 1 {
                self.restore(tries: tries - 1)
            }
        }
        check = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// The same when quitting, when nothing scheduled for later would run. The file stays, so the
    /// next launch checks once more.
    func restoreBeforeQuitting() {
        guard !saved.isEmpty else { return }
        for _ in 0..<4 {
            putBack()
            usleep(450_000)
            if isBack { return }
        }
    }

    private func putBack() {
        for target in targets() {
            guard let now = look(of: target) else { continue }
            let own = saved[target.displayKey]?[target.space]
            if isOurs(now) {
                if let back = own ?? Self.substitute(for: target.space, on: target.displayKey, in: saved) { set(back, on: target) }
            } else if let own, now["ImageFilePath"] as? String == own["ImageFilePath"] as? String {
                set(own, on: target) // black may still be about to land
            } // else you chose a new one meanwhile: keep it
        }
    }

    /// For a black Space with nothing saved under its display: its own picture if it came from
    /// another display (one unplugged, say). Otherwise it was made while sharing and gets a
    /// neighbour's, or the Mac's default when there is none.
    static func substitute(for space: String, on display: String, in saved: [String: [String: Look]]) -> Look? {
        func first(_ looks: [String: Look]?) -> Look? { looks?.min { $0.key < $1.key }?.value }
        if let moved = saved.sorted(by: { $0.key < $1.key }).compactMap({ $0.value[space] }).first { return moved }
        if let neighbour = first(saved[display]) ?? saved.sorted(by: { $0.key < $1.key }).compactMap({ first($0.value) }).first { return neighbour }
        let usual = "/System/Library/CoreServices/DefaultDesktop.heic"
        guard FileManager.default.fileExists(atPath: usual) else { return nil }
        return ["ImageFilePath": usual, "NewImageFilePath": usual, "Placement": "Crop"]
    }

    /// What to set to get `look` back, or nil if it wouldn't come back exactly: a folder that
    /// rotates, solid colours, aerials and Apple's dynamic pictures. A picture of your own does.
    static func wayBack(from look: Look) -> Look? {
        guard let path = look["ImageFilePath"] as? String, look["Change"] == nil,
              !path.hasPrefix("/System/"), !path.contains("/com.apple.") else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        var back = look
        back["NewImageFilePath"] = path
        return back
    }

    /// nil when macOS doesn't answer; empty for a solid colour.
    private func look(of target: Target) -> Look? {
        copyLook(target.display, 0, target.space as CFString)?.takeRetainedValue() as? Look
    }

    private func set(_ look: Look, on target: Target) {
        _ = setLook(target.display, look as CFDictionary, 0, 0, target.space as CFString)
    }

    private func isOurs(_ look: Look) -> Bool { look["ImageFilePath"] as? String == black.path }

    /// Every Space of every display, full-screen ones included: they show the wallpaper as they slide.
    private func targets() -> [Target] {
        let displays = copySpaces(connection())?.takeRetainedValue() as? [[String: Any]] ?? []
        let online = NSScreen.screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
        return displays.flatMap { entry -> [Target] in
            let name = entry["Display Identifier"] as? String ?? ""
            // "Main" when the displays share their Spaces.
            let ids = online.filter { name == "Main" || Self.uuid(of: $0) == name }
            let spaces = (entry["Spaces"] as? [[String: Any]] ?? []).compactMap { $0["uuid"] as? String }
            return ids.flatMap { id in spaces.map { Target(display: id, displayKey: Self.uuid(of: id), space: $0) } }
        }
    }

    private static func uuid(of display: CGDirectDisplayID) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return "\(display)" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func save() -> Bool {
        if saved.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return true
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: saved, format: .xml, options: 0) else { return false }
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    private func makeBlackPicture() -> Bool {
        if FileManager.default.fileExists(atPath: black.path) { return true }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 3,
                                            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let pixels = bitmap.bitmapData else { return false }
        memset(pixels, 0, bitmap.bytesPerRow * bitmap.pixelsHigh)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: black, options: .atomic)) != nil
    }
}
