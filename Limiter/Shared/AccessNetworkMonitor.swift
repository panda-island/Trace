import CoreTelephony
import Foundation
import Network

/// Reads the data SIM and the transport independently. An unclassified path never enables shaping.
final class AccessNetworkMonitor: NSObject, CTTelephonyNetworkInfoDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let path = NWPathMonitor()
    private let phone = CTTelephonyNetworkInfo()
    private let onChange: @Sendable (AccessNetwork) -> Void
    private var observer: (any NSObjectProtocol)?
    private var lastPath: NWPath?
    private var lastNetwork: AccessNetwork = .waiting
    private var running = false

    init(queue: DispatchQueue, onChange: @escaping @Sendable (AccessNetwork) -> Void) {
        self.queue = queue
        self.onChange = onChange
    }

    // Lifetime methods run on queue. Each monitor instance is started only once.
    func start() {
        running = true
        phone.delegate = self
        observer = NotificationCenter.default.addObserver(
            forName: .CTServiceRadioAccessTechnologyDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleRefresh()
        }
        path.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lastPath = path
            self.refresh()
        }
        path.start(queue: queue)
    }

    func stop() {
        running = false
        path.cancel()
        phone.delegate = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    func dataServiceIdentifierDidChange(_ identifier: String) {
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        queue.async { [weak self] in self?.refresh() }
    }

    private func refresh() {
        guard running, let path = lastPath else { return }
        let network: AccessNetwork
        if path.status != .satisfied {
            network = .offline
        } else if path.usesInterfaceType(.wifi) {
            network = .wifi
        } else if path.usesInterfaceType(.cellular) {
            network = .cellular(
                dataService: phone.dataServiceIdentifier,
                technologies: phone.serviceCurrentRadioAccessTechnology ?? [:],
                lte: CTRadioAccessTechnologyLTE,
                fiveG: [CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA]
            )
        } else {
            network = .other
        }
        guard network != lastNetwork else { return }
        lastNetwork = network
        onChange(network)
    }
}
