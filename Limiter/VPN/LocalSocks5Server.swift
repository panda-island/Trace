import Foundation
import NIOCore
import NIOTransportServices

/// A loopback-only SOCKS endpoint for Trace's userspace IP stack.
final class LocalSocks5Server: @unchecked Sendable {
    static let host = "127.0.0.1"
    private let group = NIOTSEventLoopGroup(loopCount: 1)
    private let lock = NSLock()
    private var listener: Channel?
    private var children: [ObjectIdentifier: Channel] = [:]
    private var stopped = false

    let username = UUID().uuidString
    let password = UUID().uuidString

    func start() throws -> UInt16 {
        let bootstrap = NIOTSListenerBootstrap(group: group)
            .childChannelInitializer { [weak self] channel in
                guard let self, self.register(channel) else {
                    return channel.close()
                }
                let id = ObjectIdentifier(channel)
                channel.closeFuture.whenComplete { [weak self] _ in self?.unregister(id) }
                return channel.pipeline.addHandler(Socks5SessionHandler(
                    group: self.group, username: self.username, password: self.password
                ))
            }
        let channel = try bootstrap.bind(host: Self.host, port: 0).wait()
        listener = channel
        guard let port = channel.localAddress?.port, let port = UInt16(exactly: port), port > 0 else {
            throw Socks5ServerConnectionError.connectFailed
        }
        return port
    }

    func stop() {
        let channels = lock.withLock {
            stopped = true
            let channels = Array(children.values)
            children.removeAll()
            return channels
        }
        listener?.close(promise: nil)
        listener = nil
        for channel in channels { channel.close(promise: nil) }
        group.shutdownGracefully(queue: .global(qos: .utility)) { _ in }
    }

    private func register(_ channel: Channel) -> Bool {
        lock.withLock {
            guard !stopped, children.count < 320 else { return false }
            children[ObjectIdentifier(channel)] = channel
            return true
        }
    }

    private func unregister(_ id: ObjectIdentifier) {
        _ = lock.withLock { children.removeValue(forKey: id) }
    }
}
