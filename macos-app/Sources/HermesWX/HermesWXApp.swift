import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep the entire app in crisp light appearance (no black background)
        NSApp.appearance = NSAppearance(named: .aqua)
        NSApp.setActivationPolicy(.regular)
        ProcessManager.shared.startMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProcessManager.shared.terminateManagedOnQuitIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }
}

@main
struct HermesWXApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var pm = ProcessManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("HermesWX", id: "main") {
            MainWindowView(pm: pm)
                .preferredColorScheme(.light)
                .onAppear {
                    NotificationManager.shared.onOpenConsole = {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                    }
                }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1120, height: 740)

        MenuBarExtra {
            MenuBarView(pm: pm)
                .preferredColorScheme(.light)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: menuBarSymbol)
                if pm.pendingCount > 0 {
                    Text("\(pm.pendingCount)")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbol: String {
        switch pm.readiness {
        case .ready:
            return "message.badge.filled.fill"
        case .starting:
            return "arrow.triangle.2.circlepath"
        case .needsLogin, .missingAesKey, .needsWeChatRestartForDylib:
            return "exclamationmark.bubble.fill"
        case .stopped, .conflictOriginalWeChat, .needsCopyInstall, .needsCopyResign:
            return "xmark.circle"
        }
    }
}
