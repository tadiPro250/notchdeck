import AVFoundation
import EventKit
import SwiftUI

/// First launch: what NotchDeck does, and the permissions behind each feature.
final class OnboardingWindowController {
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    func show(settings: AppSettings, onOpenSettings: @escaping () -> Void) {
        let view = OnboardingView(settings: settings, close: { [weak self] in
            settings.onboarded = true
            self?.window?.close()
        }, openSettings: { [weak self] in
            settings.onboarded = true
            self?.window?.close()
            onOpenSettings()
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.contentView = NSHostingView(rootView: view)
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        // It checks the permissions every two seconds: let go of it once it's closed.
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                               queue: .main) { [weak self] note in
            (note.object as? NSWindow)?.contentView = nil
            guard let self, self.window === note.object as? NSWindow else { return }
            self.window = nil
            if let observer = self.closeObserver { NotificationCenter.default.removeObserver(observer) }
            self.closeObserver = nil
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

struct OnboardingView: View {
    @ObservedObject var settings: AppSettings
    let close: () -> Void
    let openSettings: () -> Void
    @StateObject private var refresh = ViewState<Int>(0)

    private struct Permission: Identifiable {
        let id: String
        let symbol: String
        let tint: Color
        let title: String
        let detail: String
        let granted: () -> Bool
        let request: () -> Void
    }

    /// Kept, so the prompt's answer still has a store to come back to.
    private static let events = EKEventStore()

    private var permissions: [Permission] {
        func open(_ anchor: String) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
        }
        return [
            Permission(id: "ax", symbol: "keyboard.fill", tint: .blue, title: "Accessibility",
                       detail: "Replaces the macOS volume and brightness pop-up with the notch.",
                       granted: { MediaKeyInterceptor.isTrusted }, request: { open("Privacy_Accessibility") }),
            Permission(id: "cal", symbol: "calendar", tint: .red, title: "Calendars",
                       detail: "Your events, meeting countdowns and reminders before they start.",
                       granted: { EKEventStore.authorizationStatus(for: .event) == .fullAccess },
                       request: {
                           // macOS asks once. After a "no" only System Settings can change it.
                           if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
                               Self.events.requestFullAccessToEvents { _, _ in }
                           } else { open("Privacy_Calendars") }
                       }),
            Permission(id: "rem", symbol: "checklist", tint: .orange, title: "Reminders",
                       detail: "The To-do list in Desk, and alerts when a reminder is due.",
                       granted: { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess },
                       request: {
                           if EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
                               Self.events.requestFullAccessToReminders { _, _ in }
                           } else { open("Privacy_Reminders") }
                       }),
            Permission(id: "cam", symbol: "camera.fill", tint: .green, title: "Camera",
                       detail: "The Mirror tab. The camera only runs while that tab is open.",
                       granted: { AVCaptureDevice.authorizationStatus(for: .video) == .authorized },
                       request: {
                           if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                               AVCaptureDevice.requestAccess(for: .video) { _ in }
                           } else { open("Privacy_Camera") }
                       }),
            Permission(id: "fda", symbol: "moon.fill", tint: .indigo, title: "Full Disk Access (optional)",
                       detail: "Lets NotchDeck see which Focus mode is on, for the Focus live activity.",
                       granted: { FileManager.default.isReadableFile(atPath: NSHomeDirectory() + "/Library/DoNotDisturb/DB/Assertions.json") },
                       request: { open("Privacy_AllFiles") }),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to NotchDeck").font(.system(size: 24, weight: .bold))
                    Text("Hover the notch (or press \(settings.hotKey.title)) to open it. Drag files onto it to stash them.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 20)

            Text("PERMISSIONS").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.bottom, 8)
            VStack(spacing: 0) {
                ForEach(Array(permissions.enumerated()), id: \.element.id) { index, permission in
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        Image(systemName: permission.symbol)
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(permission.tint.gradient))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permission.title).font(.system(size: 13, weight: .semibold))
                            Text(permission.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if permission.granted() {
                            Label("Allowed", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.system(size: 12, weight: .medium))
                        } else {
                            Button("Allow") {
                                permission.request()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { refresh.value += 1 }
                            }
                        }
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
            .id(refresh.value)

            Text("Spotify, Music, Bluetooth and your Downloads folder ask the first time they're used. Everything can be turned off in Settings.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 12)

            Spacer(minLength: 16)
            HStack {
                Button("Open Settings", action: openSettings)
                Spacer()
                Button("Get Started", action: close)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(28)
        .frame(width: 620, height: 560)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in refresh.value += 1 }
    }
}
