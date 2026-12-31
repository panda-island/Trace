import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "trace-limiter.tunnel", qos: .utility)
    private var session: UUID?
    private var startCompletion: ((Error?) -> Void)?
    private var stopCompletions: [() -> Void] = []
    private var stopping = false
    private var monitor: AccessNetworkMonitor?
    private var bridge: TunnelBridge?
    private var relay: LocalSocks5Server?
    private var network: AccessNetwork = .waiting
    private var settings = LimiterSettings.defaults

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            guard self.session == nil else {
                completionHandler(TunnelError.bridgeUnavailable)
                return
            }
            let generation = UUID()
            self.session = generation
            self.startCompletion = completionHandler
            let config = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
            self.settings = LimiterSettings(configuration: config)
            self.network = .waiting
            self.stopping = false

            let monitor = AccessNetworkMonitor(queue: self.queue) { [weak self] network in
                self?.network = network
                self?.refreshRates()
            }
            self.monitor = monitor
            monitor.start()

            self.setTunnelNetworkSettings(Self.makeTunnelSettings()) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard self.session == generation else { return }
                    if let error {
                        self.finishStartup(error)
                        self.releaseResources()
                        return
                    }
                    self.startForwarding()
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.stopCompletions.append(completionHandler)
            guard !self.stopping else { return }
            self.stopping = true
            self.finishStartup(TunnelError.interrupted)
            self.monitor?.stop()
            self.monitor = nil
            if let bridge = self.bridge {
                bridge.stop()
            } else {
                self.releaseResources()
            }
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            guard let command = try? JSONDecoder().decode(LimiterCommand.self, from: messageData),
                  self.session != nil, !self.stopping else {
                completionHandler?(nil)
                return
            }
            if case let .setRates(updated) = command, updated.isValid {
                self.settings = updated
                self.refreshRates()
            }
            completionHandler?(try? JSONEncoder().encode(self.network))
        }
    }

    private func startForwarding() {
        let relay = LocalSocks5Server()
        self.relay = relay
        do {
            let port = try relay.start()
            guard let bridge = TunnelBridge(
                queue: queue, flow: packetFlow,
                onReady: { [weak self] in self?.finishStartup(nil) },
                onExit: { [weak self] in self?.forwardingEnded() }
            ) else { throw TunnelError.bridgeUnavailable }
            self.bridge = bridge
            refreshRates()
            try bridge.start(proxyPort: port, username: relay.username, password: relay.password)
        } catch {
            finishStartup(error)
            releaseResources()
        }
    }

    private func forwardingEnded() {
        let failed = !stopping
        let wasStarting = startCompletion != nil
        finishStartup(TunnelError.bridgeUnavailable)
        releaseResources()
        if failed, !wasStarting { cancelTunnelWithError(TunnelError.bridgeUnavailable) }
    }

    private func finishStartup(_ error: Error?) {
        let completion = startCompletion
        startCompletion = nil
        completion?(error)
    }

    private func releaseResources() {
        monitor?.stop()
        monitor = nil
        relay?.stop()
        relay = nil
        bridge = nil
        session = nil
        stopping = false
        let pending = stopCompletions
        stopCompletions.removeAll()
        for complete in pending { complete() }
    }

    private func refreshRates() {
        bridge?.setRates(network == .lte ? settings : nil)
    }

    private static func makeTunnelSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: LocalSocks5Server.host)
        let ipv4 = NEIPv4Settings(addresses: [TunnelBridge.ipv4], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(addresses: [TunnelBridge.ipv6], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        settings.mtu = NSNumber(value: TunnelBridge.mtu)
        return settings
    }
}
