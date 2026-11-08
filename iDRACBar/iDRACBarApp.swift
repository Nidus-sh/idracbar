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

/// Coordinates the controllers and the 15-second status poll.
@MainActor
final class AppModel: ObservableObject {
    static let pollInterval: Duration = .seconds(15)

    let client: IDRACClient
    let power: PowerController
    let fans: FanController

    @Published private(set) var isConfigured: Bool
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastUpdated: Date?

    private var pollTask: Task<Void, Never>?

    init() {
        let client = IDRACClient(config: AppSettings.loadConfig())
        self.client = client
        self.power = PowerController(client: client)
        self.fans = FanController(client: client)
        self.isConfigured = client.isConfigured
    }

    var host: String { client.config.host }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            if let self, self.isConfigured {
                await self.fans.syncToAutomaticOnLaunch()
            }
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: Self.pollInterval) } catch { return }
            }
        }
    }

    /// Polls power state and sensors. Overlapping calls are dropped, so menu-open
    /// refreshes and timer refreshes don't pile up.
    func refresh() async {
        guard isConfigured, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        async let powerRefresh: Void = power.refresh()
        async let sensorRefresh: Void = fans.refreshSensors()
        _ = await (powerRefresh, sensorRefresh)
        lastUpdated = Date()
    }

    /// Applies new connection settings. If the fans were in manual mode on the old
    /// connection, restores Auto there first so the old server isn't left in manual mode.
    func applyConnectionSettings(_ config: IDRACConfig) async {
        if fans.mode == .manual {
            await fans.restoreAutomatic()
        }
        client.updateConfig(config)
        isConfigured = client.isConfigured
        power.reset()
        fans.reset()
        lastUpdated = nil
        if isConfigured {
            await fans.syncToAutomaticOnLaunch()
            await refresh()
        }
    }

    /// Runs on the main thread during termination and blocks until the restore command finishes or times out.
    func prepareForQuit() {
        pollTask?.cancel()
        fans.restoreAutomaticBeforeQuit()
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
