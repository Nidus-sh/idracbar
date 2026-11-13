import AppKit
import SwiftUI

@main
struct iDRACBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: appDelegate.model)
        } label: {
            MenuBarIcon(fans: appDelegate.model.fans, power: appDelegate.model.power)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        installSignalHandlers()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Restore the iDRAC's automatic thermal control before exiting.
        model.prepareForQuit()
    }

    /// Converts SIGTERM/SIGINT (for example `killall iDRACBar`) into a normal quit, so the
    /// Auto restore still runs. SIGKILL and crashes can't be caught. See FanController.swift.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }
}

/// Status-bar icon. Shows a warning glyph when a temperature is over the threshold.
struct MenuBarIcon: View {
    @ObservedObject var fans: FanController
    @ObservedObject var power: PowerController
    @AppStorage(AppSettings.thresholdKey) private var threshold = AppSettings.defaultTemperatureThreshold

    var body: some View {
        if fans.temperatureWarning(threshold: threshold) != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityLabel("iDRAC temperature warning")
        } else if fans.mode == .manual {
            Image(systemName: "fan")
                .accessibilityLabel("iDRAC, fans in manual mode")
        } else {
            Image(systemName: "server.rack")
                .accessibilityLabel("iDRAC, power \(power.state.label)")
        }
    }
}

/// Brings this agent app (LSUIElement) to the front so its windows and alerts appear on top.
@MainActor
func activateApp() {
    if #available(macOS 14.0, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}
