import Combine
import SwiftUI
import UIKit

@main
struct iDRACMobileApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var lifecycle = FanLifecycle()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // A write to a socket iOS has torn down raises SIGPIPE, which kills the process by
        // default. Socket errors are already handled as thrown errors, so ignore the signal.
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { lifecycle.start(model: model) }
        }
        .onChange(of: scenePhase) { _, phase in
            lifecycle.scenePhaseChanged(phase, model: model)
        }
    }
}

/// iOS-specific fan safety.
///
/// By default a manual fan speed is permanent: it stays in place after the app leaves the
/// screen or is closed. The app remembers the speed (IPMI can't read the fan mode back),
/// shows it at the next launch, and re-sends it at launch and whenever the app returns to
/// the foreground, because an iDRAC reset or reboot quietly returns the fans to Auto.
///
/// Users can opt in to “Return fans to Auto when leaving the app” in Settings. Then the app
/// restores Auto each time it goes to the background and at launch, like the Mac app on quit.
@MainActor
final class FanLifecycle: ObservableObject {
    private var started = false
    private var cancellables: Set<AnyCancellable> = []

    func start(model: AppModel) {
        guard !started else { return }
        started = true

        if !MobileSettings.restoreAutoWhenLeaving, let percent = MobileSettings.persistedManualPercent,
           model.isConfigured {
            model.fans.adoptPersistedManual(percent: percent)
            model.start(restoreAutomaticFans: false)
            Task { await model.fans.reassertManual() }
        } else {
            MobileSettings.persistedManualPercent = nil
            model.start(restoreAutomaticFans: true)
        }

        // Remember what the hardware was last told, for the next launch.
        model.fans.$mode
            .combineLatest(model.fans.$appliedPercent)
            .sink { mode, applied in
                MobileSettings.persistedManualPercent = mode == .manual ? applied : nil
            }
            .store(in: &cancellables)
    }

    func scenePhaseChanged(_ phase: ScenePhase, model: AppModel) {
        switch phase {
        case .active:
            guard started else { return }
            Task {
                if model.fans.mode == .manual, !MobileSettings.restoreAutoWhenLeaving {
                    await model.fans.reassertManual()
                }
                await model.refresh()
            }
        case .background:
            guard model.fans.mode == .manual, MobileSettings.restoreAutoWhenLeaving else { return }
            restoreAutomaticInBackground(model: model)
        default:
            break
        }
    }

    /// Asks iOS for background time and sends the restore-Auto command before suspension.
    private func restoreAutomaticInBackground(model: AppModel) {
        let task = BackgroundTaskToken()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "Restore automatic fan control") {
            task.end()
        }
        Task {
            await model.fans.restoreAutomatic()
            task.end()
        }
    }
}

@MainActor
private final class BackgroundTaskToken {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// iOS-only preferences, alongside the shared `AppSettings`.
enum MobileSettings {
    /// Off by default, so a manual fan speed is permanent. (The earlier
    /// "keepManualFanSpeedInBackground" key, which defaulted the other way, is no longer read.)
    static let restoreAutoKey = "restoreAutoFansWhenLeavingApp"
    static let persistedPercentKey = "persistedManualFanPercent"

    static var restoreAutoWhenLeaving: Bool {
        UserDefaults.standard.bool(forKey: restoreAutoKey)
    }

    /// Manual speed last applied, or nil when the fans were last left in Auto.
    static var persistedManualPercent: Int? {
        get { UserDefaults.standard.object(forKey: persistedPercentKey) as? Int }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: persistedPercentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: persistedPercentKey)
            }
        }
    }
}
