import Foundation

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

    /// Starts polling. With `restoreAutomaticFans`, first sends the restore-Auto command so the
    /// UI matches the hardware (see FanController). The iOS app passes false when the user has
    /// chosen to keep a manual fan speed between launches.
    func start(restoreAutomaticFans: Bool = true) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            if restoreAutomaticFans, let self, self.isConfigured {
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
