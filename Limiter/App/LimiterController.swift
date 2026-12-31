import Foundation
import NetworkExtension
import SwiftUI

@MainActor
final class LimiterController: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var network: AccessNetwork = .waiting
    @Published private(set) var rates = LimiterSettings.defaults
    @Published private(set) var busy = false
    @Published var errorMessage: String?

    private var manager: NETunnelProviderManager?
    private var observation: (any NSObjectProtocol)?
    private var networkMonitor: AccessNetworkMonitor?
    private let networkQueue = DispatchQueue(label: "trace-limiter.app-network", qos: .utility)

    private var providerID: String { (Bundle.main.bundleIdentifier ?? "com.pandaisland.tracelimiter") + ".vpn" }

    func activate() async {
        if observation == nil {
            observation = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.readVPNStatus() }
            }
        }
        if networkMonitor == nil {
            let monitor = AccessNetworkMonitor(queue: networkQueue) { [weak self] network in
                Task { @MainActor in self?.network = network }
            }
            networkMonitor = monitor
            networkQueue.async { monitor.start() }
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await reload() } catch { report(error) }
    }

    func pauseNetworkDisplay() {
        guard let monitor = networkMonitor else { return }
        networkMonitor = nil
        networkQueue.async { monitor.stop() }
    }

    func setEnabled(_ value: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if value {
                let manager = self.manager ?? NETunnelProviderManager()
                try await store(manager, enabled: true, rates: rates)
                // On Demand handles transitions even after the app is suspended.
                switch network {
                case .lte, .fiveG, .otherCellular, .unidentifiedCellular:
                    if manager.connection.status == .disconnected {
                        try manager.connection.startVPNTunnel()
                        readVPNStatus()
                    }
                default: break
                }
            } else if let manager {
                try await store(manager, enabled: false, rates: rates)
                manager.connection.stopVPNTunnel()
                readVPNStatus()
            }
        } catch {
            try? await reload()
            report(error)
        }
    }

    func saveRates(_ updated: LimiterSettings) async -> Bool {
        guard updated.isValid, !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            if let manager {
                try await store(manager, enabled: enabled, rates: updated)
                if let session = manager.connection as? NETunnelProviderSession, session.status == .connected {
                    let message = try JSONEncoder().encode(LimiterCommand.setRates(updated))
                    try session.sendProviderMessage(message) { [weak self] reply in
                        guard reply == nil else { return }
                        Task { @MainActor in self?.errorMessage = "已儲存頻寬。VPN 下次連線時會套用設定。" }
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
    }

    private func reload() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let existing = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID }
        refresh(using: existing)
    }

    private func refresh(using manager: NETunnelProviderManager?) {
        self.manager = manager
        enabled = manager?.isEnabled == true && manager?.isOnDemandEnabled == true
        if let manager {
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
}
