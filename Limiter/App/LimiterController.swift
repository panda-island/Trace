import Foundation
import NetworkExtension
import SwiftUI

@MainActor
final class LimiterController: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var onDemandConfigured = false
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var network: AccessNetwork = .waiting
    @Published private(set) var rates = LimiterSettings.defaults
    @Published private(set) var busy = false
    @Published var errorMessage: String?

    private let preferences: AutomaticLimiterPreferences
    private var manager: NETunnelProviderManager?
    private var observation: (any NSObjectProtocol)?
    private var networkMonitor: AccessNetworkMonitor?
    private var networkMonitorID: UUID?
    private let networkQueue = DispatchQueue(label: "trace-limiter.app-network", qos: .utility)

    private var providerID: String { (Bundle.main.bundleIdentifier ?? "com.pandaisland.tracelimiter") + ".vpn" }

    init() {
        let preferences = AutomaticLimiterPreferences()
        self.preferences = preferences
        _enabled = Published(initialValue: preferences.isEnabled)
    }

    func activate() {
        if observation == nil {
            observation = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.readVPNStatus() }
            }
        }
        if networkMonitor == nil {
            let monitorID = UUID()
            networkMonitorID = monitorID
            let monitor = AccessNetworkMonitor(queue: networkQueue) { [weak self] network in
                Task { @MainActor in
                    guard let self, self.networkMonitorID == monitorID else { return }
                    self.network = network
                    if !self.busy { self.connectOnCellular() }
                }
            }
            networkMonitor = monitor
            networkQueue.async { monitor.start() }
        }
        // The system permission prompt can change the scene phase while VPN preferences are saving.
        Task { await synchronizeVPN(userInitiated: false) }
    }

    func pauseNetworkDisplay() {
        guard let monitor = networkMonitor else { return }
        networkMonitor = nil
        networkMonitorID = nil
        network = .waiting
        networkQueue.async { monitor.stop() }
    }

    func setEnabled(_ value: Bool) async {
        guard !busy else { return }
        preferences.isEnabled = value
        enabled = value
        await synchronizeVPN(userInitiated: value)
    }

    func retryVPNSetup() async {
        await synchronizeVPN(userInitiated: true)
    }

    private func synchronizeVPN(userInitiated: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let mayInstallVPN = preferences.shouldInstallVPN(userInitiated: userInitiated)
        do {
            do {
                try await applyVPNPreference(mayInstallVPN: mayInstallVPN)
            } catch let error as NEVPNError where error.code == .configurationStale {
                try await applyVPNPreference(mayInstallVPN: mayInstallVPN)
            }
            connectOnCellular()
        } catch {
            try? await reload()
            report(error)
        }
    }

    private func applyVPNPreference(mayInstallVPN: Bool) async throws {
        try await reload()
        if let manager {
            if preferences.shouldUpdateVPN(isEnabled: manager.isEnabled, isOnDemandEnabled: manager.isOnDemandEnabled) {
                try await store(manager, enabled: enabled, rates: rates)
            }
            if !enabled, [.connecting, .connected, .reasserting].contains(manager.connection.status) {
                manager.connection.stopVPNTunnel()
                readVPNStatus()
            }
        } else if mayInstallVPN {
            let newManager = NETunnelProviderManager()
            try await newManager.loadFromPreferences()
            preferences.hasAttemptedVPNSetup = true
            try await store(newManager, enabled: true, rates: rates)
        }
    }

    private func connectOnCellular() {
        guard enabled, onDemandConfigured, network.usesCellular, let manager,
              manager.connection.status == .disconnected else { return }
        // The foreground can connect immediately. iOS handles subsequent On Demand connections.
        do { try manager.connection.startVPNTunnel() } catch { report(error) }
        readVPNStatus()
    }

    func saveRates(_ updated: LimiterSettings) async -> Bool {
        guard updated.isValid, !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            try await reload()
            if let manager, let configuration = manager.protocolConfiguration as? NETunnelProviderProtocol {
                configuration.providerConfiguration = updated.configuration
                manager.protocolConfiguration = configuration
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
                refresh(using: manager)
                if let session = manager.connection as? NETunnelProviderSession, session.status == .connected {
                    let message = try JSONEncoder().encode(LimiterCommand.setRates(updated))
                    do {
                        try session.sendProviderMessage(message) { [weak self] reply in
                            guard reply == nil else { return }
                            Task { @MainActor in self?.reportDeferredRates() }
                        }
                    } catch {
                        reportDeferredRates()
                    }
                }
            } else {
                rates = updated
            }
            UserDefaults.standard.set(updated.download, forKey: "downloadMbps")
            UserDefaults.standard.set(updated.upload, forKey: "uploadMbps")
            return true
        } catch {
            try? await reload()
            report(error)
            return false
        }
    }

    private func store(_ manager: NETunnelProviderManager, enabled: Bool, rates: LimiterSettings) async throws {
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = providerID
        configuration.serverAddress = "Trace Limiter（本機）"
        configuration.providerConfiguration = rates.configuration
        configuration.disconnectOnSleep = false
        manager.localizedDescription = "Trace Limiter"
        manager.protocolConfiguration = configuration

        let wifi = NEOnDemandRuleDisconnect()
        wifi.interfaceTypeMatch = .wiFi
        let cellular = NEOnDemandRuleConnect()
        cellular.interfaceTypeMatch = .cellular
        manager.onDemandRules = [wifi, cellular, NEOnDemandRuleDisconnect()]
        manager.isOnDemandEnabled = enabled
        manager.isEnabled = enabled
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        refresh(using: manager)
        guard manager.isEnabled == enabled, manager.isOnDemandEnabled == enabled else {
            throw VPNPreferencesError.settingsNotApplied
        }
    }

    private func reload() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let existing = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID }
        refresh(using: existing)
    }

    private func refresh(using manager: NETunnelProviderManager?) {
        self.manager = manager
        onDemandConfigured = manager?.isEnabled == true && manager?.isOnDemandEnabled == true
        if let manager {
            preferences.hasAttemptedVPNSetup = true
            rates = LimiterSettings(configuration: (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration)
        } else {
            rates = LimiterSettings(configuration: UserDefaults.standard.dictionaryRepresentation())
        }
        readVPNStatus()
    }

    private func readVPNStatus() {
        status = manager?.connection.status ?? .invalid
    }

    private func report(_ error: Error) {
        errorMessage = "無法更新本機 VPN。\n\(error.localizedDescription)"
    }

    private func reportDeferredRates() {
        errorMessage = "已儲存頻寬。VPN 下次連線時會套用設定。"
    }
}

private enum VPNPreferencesError: LocalizedError {
    case settingsNotApplied

    var errorDescription: String? { "iOS 尚未套用自動限速的 VPN 設定。" }
}
