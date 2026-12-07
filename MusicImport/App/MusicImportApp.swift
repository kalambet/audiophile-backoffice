import AppKit
import SwiftUI
#if SWIFT_PACKAGE
import MusicImportCore
#endif

@main
struct MusicImportApp: App {
    @NSApplicationDelegateAdaptor(MusicImportLifecycle.self) private var lifecycle
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            let model = lifecycle.model
            Button("Open Music Import") {
                lifecycle.openMainWindow { openWindow(id: "import") }
            }
            Divider()
            Text(model.syncStatus)
            if model.isSyncPaused {
                Button("Resume Sync") { model.resumeSync() }
                    .disabled(!model.canResumeSync)
            } else {
                Button("Pause Sync") { model.pauseSync() }
                    .disabled(!model.canPauseSync)
            }
            Divider()
            Button("Quit Music Import") { NSApp.terminate(nil) }
        } label: {
            #if SWIFT_PACKAGE
            Label("Music Import", systemImage: "record.circle")
            #else
            Label("Music Import", image: "DualRecordsMenuBar")
            #endif
        }

        Window("Music Import", id: "import") {
            ImportView(model: lifecycle.model)
                .frame(minWidth: 880, minHeight: 575)
                .background {
                    MainWindowAttachment(attach: lifecycle.attach)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .defaultSize(width: 1080, height: 720)
        .defaultLaunchBehavior(.presented)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
private final class MusicImportLifecycle: NSObject, NSApplicationDelegate {
    let model = ImportModel()
    private weak var mainWindow: NSWindow?
    private var foregroundRequested = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(mainWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(mainWindowDidBecomeKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        model.restore()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        requestForeground()
        focusRequestedWindow()
        return foregroundRequested
    }

    func attach(_ window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        NSApp.setActivationPolicy(.regular)
        if foregroundRequested {
            Task { @MainActor [weak self] in self?.focusRequestedWindow() }
        }
    }

    func openMainWindow(create: () -> Void) {
        requestForeground()
        focusRequestedWindow()
        if foregroundRequested {
            create()
            focusRequestedWindow()
        }
    }

    private func requestForeground() {
        foregroundRequested = true
        NSApp.setActivationPolicy(.regular)
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
    }

    private func focusRequestedWindow() {
        guard foregroundRequested, let mainWindow, mainWindow.isVisible || mainWindow.isMiniaturized else { return }
        foregroundRequested = false
        if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
        mainWindow.makeKeyAndOrderFront(nil)
        mainWindow.orderFrontRegardless()
    }

    @objc private func mainWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        foregroundRequested = false
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func mainWindowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        focusRequestedWindow()
    }
}

private struct MainWindowAttachment: NSViewRepresentable {
    let attach: (NSWindow) -> Void

    func makeNSView(context: Context) -> AttachmentView {
        AttachmentView(attach: attach)
    }

    func updateNSView(_ nsView: AttachmentView, context: Context) {}

    final class AttachmentView: NSView {
        private let attach: (NSWindow) -> Void

        init(attach: @escaping (NSWindow) -> Void) {
            self.attach = attach
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach(window) }
        }
    }
}
