import Foundation
import NetworkExtension
import SwiftUI

@MainActor
final class LimiterController: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var hasLoadedVPN = false
    @Published private(set) var hasVPNProfile = false
    @Published private(set) var network: AccessNetwork = .waiting
    @Published private(set) var rates = LimiterSettings.defaults
    @Published private(set) var busy = false
    @Published var errorMessage: String?

    private var manager: NETunnelProviderManager?
    private var networkMonitor: AccessNetworkMonitor?
    private var networkMonitorID: UUID?
    private let networkQueue = DispatchQueue(label: "trace-limiter.app-network", qos: .utility)

    private var providerID: String { (Bundle.main.bundleIdentifier ?? "com.pandaisland.tracelimiter") + ".vpn" }

    func activate() {
        if networkMonitor == nil {
            let monitorID = UUID()
            networkMonitorID = monitorID
            let monitor = AccessNetworkMonitor(queue: networkQueue) { [weak self] network in
                Task { @MainActor in
                    guard let self, self.networkMonitorID == monitorID else { return }
                    self.network = network
                }
            }
            networkMonitor = monitor
            networkQueue.async { monitor.start() }
        }
        readVPNStatus()
        Task { await reloadVPN(migrateLegacyProfile: true) }
    }

    func pauseNetworkDisplay() {
        guard let monitor = networkMonitor else { return }
        networkMonitor = nil
        networkMonitorID = nil
        network = .waiting
        networkQueue.async { monitor.stop() }
    }

    func readVPNStatus() {
        status = manager?.connection.status ?? .invalid
    }

    func reloadVPN(migrateLegacyProfile: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await reload()
            guard migrateLegacyProfile else { return }
            do {
                try await migrateProfileIfNeeded()
            } catch let error as NEVPNError where error.code == .configurationStale {
                try await reload()
                try await migrateProfileIfNeeded()
            }
        } catch {
            report(error)
        }
    }

    func setConnection(_ action: VPNConnectionAction) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            do {
                try await applyConnectionAction(action)
            } catch let error as NEVPNError where error.code == .configurationStale {
                try await applyConnectionAction(action)
            }
        } catch {
            try? await reload()
            report(error)
        }
    }

    private func applyConnectionAction(_ action: VPNConnectionAction) async throws {
        try await reload()
        try await migrateProfileIfNeeded()
        guard VPNConnectionAction(status: status) == action else { return }
        switch action {
        case .connect:
            let manager = try await managerReadyToConnect()
            if VPNConnectionAction(status: manager.connection.status) == .connect {
                try manager.connection.startVPNTunnel()
            }
        case .disconnect:
            manager?.connection.stopVPNTunnel()
        }
        readVPNStatus()
    }

    private func managerReadyToConnect() async throws -> NETunnelProviderManager {
        if let manager {
            if !manager.isEnabled {
                manager.isEnabled = true
                try await saveAndReload(manager)
            }
            return manager
        }

        let manager = NETunnelProviderManager()
        try await manager.loadFromPreferences()
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = providerID
        configuration.serverAddress = "Trace Limiter（本機）"
        configuration.providerConfiguration = rates.configuration
        configuration.disconnectOnSleep = false
        manager.localizedDescription = "Trace Limiter"
        manager.protocolConfiguration = configuration
        manager.isEnabled = true
        try await saveAndReload(manager)
        return manager
    }

    private func migrateProfileIfNeeded() async throws {
        guard let manager, manager.isOnDemandEnabled || !(manager.onDemandRules ?? []).isEmpty else { return }

        // Update the existing profile in place so iOS Shortcuts retains its VPN selection.
        manager.isOnDemandEnabled = false
        manager.onDemandRules = nil
        manager.isEnabled = true
        try await saveAndReload(manager)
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
                try await saveAndReload(manager)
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

    private func saveAndReload(_ manager: NETunnelProviderManager) async throws {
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
        hasVPNProfile = manager != nil
        if let manager {
            rates = LimiterSettings(configuration: (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration)
        } else {
            rates = LimiterSettings(configuration: UserDefaults.standard.dictionaryRepresentation())
        }
        readVPNStatus()
        hasLoadedVPN = true
    }

    private func report(_ error: Error) {
        errorMessage = "無法更新本機 VPN。\n\(error.localizedDescription)"
    }

    private func reportDeferredRates() {
        errorMessage = "已儲存頻寬。VPN 下次連線時會套用設定。"
    }
}
