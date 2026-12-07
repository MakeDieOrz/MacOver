import Foundation
import Observation
import PlayCoverTelemetry
import SwiftUI
import Synchronization

@Observable
nonisolated final class PlayCoverDependencies: Sendable {
    let alertPresenter: AlertPresenter
    let startupAlerts: StartupAlertCenter
    let toastVM: ToastVM
    let modifierKeyObserver: ModifierKeyObserver
    let keyCoverPreferences: KeyCoverPreferences
    let installPreferences: InstallPreferences
    let uninstallPreferences: UninstallPreferences
    let uiPreferences: UIPreferences
    let log: Log
    let keyCoverObservable: KeyCoverObservable
    let keyCoverPassword: KeyCoverPassword
    let keyCover: KeyCover
    let soundDeviceService: SoundDeviceService
    let notifyService: NotifyService
    let cacher: Cacher
    let installVM: InstallVM
    let downloadVM: DownloadVM
    let appsVM: AppsVM
    let storeVM: StoreVM
    let versionCheck: VersionCheck
    let urlObservable: URLObservable
    let urlHandler: URLHandler
    let appIntegrity: AppIntegrity
    let mitmCoordinator: MITMProxyCoordinator
    let runningAppsMonitor: RunningAppsMonitor
    let mcpPreferences: MCPPreferences
    let mcpExtensionStore: MCPExtensionStore
    let mcpCoordinator: MCPHostCoordinator
    let containerRuntime: MCContainerRuntimeCoordinator
    let lumineCoordinator: LumineAgentCoordinator
    let telemetryStore: TelemetryStore
    let telemetryEngine: TelemetryEngineActor
    @ObservationIgnored private let deferredStartupStarted = Mutex<Bool>(false)
    @ObservationIgnored private let telemetryObservers = Mutex<[NSObjectProtocol]>([])

    @MainActor
    init(
        userDefaults: UserDefaults = .standard,
        loadInitialData: Bool = !ProcessInfo.isRunningUnitTests,
        configureDiagnostics: Bool = true,
        containerRuntime: MCContainerRuntimeCoordinator? = nil
    ) {
        let hostInitSpan = PerformanceSignpost.beginInterval("HostDependenciesInit")
        defer { PerformanceSignpost.endInterval("HostDependenciesInit", hostInitSpan) }

        let alertPresenter = AlertPresenter()
        let startupAlerts = StartupAlertCenter()
        let toastVM = ToastVM()
        let modifierKeyObserver = ModifierKeyObserver()
        let keyCoverPreferences = KeyCoverPreferences(userDefaults: userDefaults)
        let installPreferences = InstallPreferences(userDefaults: userDefaults)
        let uninstallPreferences = UninstallPreferences(userDefaults: userDefaults)
        let uiPreferences = UIPreferences(userDefaults: userDefaults)
        let log = Log(alertPresenter: alertPresenter)
        let keyCoverObservable = KeyCoverObservable(preferences: keyCoverPreferences)
        let keyCoverPassword = KeyCoverPassword(
            preferences: keyCoverPreferences,
            observable: keyCoverObservable
        )
        let keyCover = KeyCover(
            preferences: keyCoverPreferences,
            passwordStore: keyCoverPassword,
            observable: keyCoverObservable
        )
        keyCoverPassword.attachKeyCover(keyCover)
        keyCoverObservable.attachKeyCover(keyCover)

        let soundDeviceService = SoundDeviceService(startupAlerts: startupAlerts)
        let notifyService = NotifyService()
        let cacher = Cacher()
        let installVM = InstallVM()
        let downloadVM = DownloadVM()
        let appsVM = AppsVM(loadOnInit: false)
        let storeVM = StoreVM(resolveOnInit: false)
        let versionCheck = VersionCheck()
        let urlObservable = URLObservable()
        let urlHandler = URLHandler()
        let appIntegrity = AppIntegrity()
        let mitmCoordinator = MITMProxyCoordinator()
        let runningAppsMonitor = RunningAppsMonitor(observeWorkspace: loadInitialData)
        let mcpPreferences = MCPPreferences(userDefaults: userDefaults)
        let mcpExtensionStore = MCPExtensionStore()
        let mcpCoordinator = MCPHostCoordinator(preferences: mcpPreferences, extensionStore: mcpExtensionStore)
        let resolvedContainerRuntime = containerRuntime ?? MCContainerRuntimeCoordinator(autoLoad: loadInitialData)
        let lumineCoordinator = LumineAgentCoordinator(userDefaults: userDefaults)
        let telemetryStore = TelemetryStore()
        let telemetryEngine = TelemetryEngineActor(store: telemetryStore)

        self.alertPresenter = alertPresenter
        self.startupAlerts = startupAlerts
        self.toastVM = toastVM
        self.modifierKeyObserver = modifierKeyObserver
        self.keyCoverPreferences = keyCoverPreferences
        self.installPreferences = installPreferences
        self.uninstallPreferences = uninstallPreferences
        self.uiPreferences = uiPreferences
        self.log = log
        self.keyCoverObservable = keyCoverObservable
        self.keyCoverPassword = keyCoverPassword
        self.keyCover = keyCover
        self.soundDeviceService = soundDeviceService
        self.notifyService = notifyService
        self.cacher = cacher
        self.installVM = installVM
        self.downloadVM = downloadVM
        self.appsVM = appsVM
        self.storeVM = storeVM
        self.versionCheck = versionCheck
        self.urlObservable = urlObservable
        self.urlHandler = urlHandler
        self.appIntegrity = appIntegrity
        self.mitmCoordinator = mitmCoordinator
        self.runningAppsMonitor = runningAppsMonitor
        self.mcpPreferences = mcpPreferences
        self.mcpExtensionStore = mcpExtensionStore
        self.mcpCoordinator = mcpCoordinator
        self.containerRuntime = resolvedContainerRuntime
        self.lumineCoordinator = lumineCoordinator
        self.telemetryStore = telemetryStore
        self.telemetryEngine = telemetryEngine

        appsVM.dependencies = self
        versionCheck.dependencies = self
        urlHandler.dependencies = self
        cacher.appsVM = appsVM
        runningAppsMonitor.dependencies = self
        mcpCoordinator.dependencies = self
        lumineCoordinator.dependencies = self

        if configureDiagnostics {
            let logRef = log
            let toastRef = toastVM
            PlayCoverDiagnostics.configure(
                logHandler: { message, isError in
                    logRef.log(message, isError: isError)
                },
                errorHandler: { message in
                    logRef.error(message)
                },
                messageHandler: { message in
                    logRef.msg(message)
                },
                toastHandler: { kind, details, timeRemaining in
                    let mapped: ToastType
                    switch kind {
                    case .notice:
                        mapped = .notice
                    case .error:
                        mapped = .error
                    case .network:
                        mapped = .network
                    }
                    toastRef.showToast(toastType: mapped, toastDetails: details, timeRemaining: timeRemaining)
                },
                activeToastChecker: { kind in
                    let mapped: ToastType
                    switch kind {
                    case .notice:
                        mapped = .notice
                    case .error:
                        mapped = .error
                    case .network:
                        mapped = .network
                    }
                    return toastRef.hasToast(ofType: mapped)
                }
            )
        }

        if loadInitialData {
            appsVM.loadCachedIndexIfAvailable()
            PlayTools.installOnSystem()
            appsVM.fetchAppsIfNeeded()
        }
    }

    @MainActor
    func performDeferredStartupTasks() async {
        let shouldRun = deferredStartupStarted.withLock { started -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldRun else { return }
        await Task.yield()

        storeVM.resolveSourcesIfNeeded()
        keyCoverObservable.refreshAsync()
        soundDeviceService.prepareSoundDevice()
        notifyService.allowNotify()
        mcpCoordinator.startIfEnabled()

        if !ProcessInfo.isRunningUnitTests {
            let engine = telemetryEngine
            let center = NotificationCenter.default
            let activeObserver = center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { await engine.setUIVisible(true) }
            }
            let resignObserver = center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { await engine.setUIVisible(false) }
            }
            telemetryObservers.withLock {
                $0.append(contentsOf: [activeObserver, resignObserver])
            }
            let isActive = NSApplication.shared.isActive
            Task {
                await engine.setUIVisible(isActive)
                _ = await engine.refreshCrashes()
            }
        }
    }
}
