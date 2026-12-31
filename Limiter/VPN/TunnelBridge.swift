import Darwin
import Foundation
import LimiterHevEngine
import NetworkExtension

/// Moves IPv4/IPv6 packets between the system and Trace's userspace network stack.
final class TunnelBridge: @unchecked Sendable {
    static let mtu = 1400
    static let ipv4 = "198.18.0.1"
    static let ipv6 = "fd3a:4d91:6f2c::1"

    private let queue: DispatchQueue
    private let flow: NEPacketTunnelFlow
    private let engine: OpaquePointer
    private let onReady: () -> Void
    private let onExit: () -> Void
    private var socket: Int32 = -1
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var workerStarted = false
    private var stopped = false
    private var downloadContinuationPending = false
    private var upload = PacketPacer()
    private var download = PacketPacer()
    private var inputBuffer = [UInt8](repeating: 0, count: mtu + 4)

    init?(queue: DispatchQueue, flow: NEPacketTunnelFlow, onReady: @escaping () -> Void, onExit: @escaping () -> Void) {
        guard let engine = limiter_hev_create() else { return nil }
        self.queue = queue
        self.flow = flow
        self.engine = engine
        self.onReady = onReady
        self.onExit = onExit
    }

    deinit { limiter_hev_destroy(engine) }

    // Start, reconfiguration and stop are serialized on queue.
    func start(proxyPort: UInt16, username: String, password: String) throws {
        var sockets = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets) == 0 else { throw TunnelError.bridgeUnavailable }
        let engineSocket = sockets[0]
        let bridgeSocket = sockets[1]
        for descriptor in sockets {
            // Hold a paced burst without growing the in-memory packet queues.
            var bufferSize: Int32 = 256 * 1024
            let length = socklen_t(MemoryLayout<Int32>.size)
            _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &bufferSize, length)
            _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &bufferSize, length)
        }
        let flags = fcntl(bridgeSocket, F_GETFL, 0)
        guard flags >= 0, fcntl(bridgeSocket, F_SETFL, flags | O_NONBLOCK) == 0 else {
            close(engineSocket)
            close(bridgeSocket)
            throw TunnelError.bridgeUnavailable
        }
        socket = bridgeSocket
        let source = DispatchSource.makeReadSource(fileDescriptor: bridgeSocket, queue: queue)
        source.setEventHandler { [weak self] in self?.readDownload() }
        source.setCancelHandler { close(bridgeSocket) }
        self.source = source
        source.resume()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.drainPacingQueues() }
        self.timer = timer
        timer.resume()

        let configuration = Data("""
        tunnel:
          name: limiter
          mtu: \(Self.mtu)
          multi-queue: false
          ipv4: \(Self.ipv4)
          ipv6: '\(Self.ipv6)'
        socks5:
          address: '\(LocalSocks5Server.host)'
          port: \(proxyPort)
          username: '\(username)'
          password: '\(password)'
          udp: 'udp'
        misc:
          task-stack-size: 36864
          tcp-buffer-size: 16384
          udp-recv-buffer-size: 65536
          udp-copy-buffer-nums: 8
          max-session-count: 256
          tcp-read-write-timeout: 300000
          udp-read-write-timeout: 60000
          connect-timeout: 10000
        """.utf8)
        workerStarted = true
        DispatchQueue.global(qos: .utility).async { [self] in
            let context = Unmanaged.passUnretained(self).toOpaque()
            _ = configuration.withUnsafeBytes { bytes in
                limiter_hev_run(engine, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count), engineSocket, { context in
                    guard let context else { return }
                    let bridge = Unmanaged<TunnelBridge>.fromOpaque(context).takeUnretainedValue()
                    bridge.queue.async { bridge.started() }
                }, context)
            }
            close(engineSocket)
            queue.async {
                self.closeSources()
                self.onExit()
            }
        }
    }

    func setRates(_ settings: LimiterSettings?) {
        let now = DispatchTime.now().uptimeNanoseconds
        upload.setRate(settings?.upload, now: now)
        download.setRate(settings?.download, now: now)
        drainPacingQueues()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        timer = nil
        upload = PacketPacer()
        download = PacketPacer()
        if workerStarted {
            limiter_hev_stop(engine)
        } else {
            closeSources()
            onExit()
        }
    }

    private func started() {
        guard !stopped else { return }
        readUpload()
        onReady()
    }

    private func closeSources() {
        stopped = true
        timer?.cancel()
        timer = nil
        socket = -1
        source?.cancel()
        source = nil
    }

    private func readUpload() {
        flow.readPackets { [weak self] payloads, protocols in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                let packets = zip(payloads, protocols).compactMap { payload, number -> TunnelPacket? in
                    let family = number.int32Value
                    guard family == AF_INET || family == AF_INET6 else { return nil }
                    return TunnelPacket(payload: payload, addressFamily: family)
                }
                let ready = self.upload.submit(packets, now: DispatchTime.now().uptimeNanoseconds)
                self.writeToEngine(ready)
                self.scheduleWakeup()
                self.readUpload()
            }
        }
    }

    private func readDownload() {
        guard !stopped, socket >= 0 else { return }
        var batch: [TunnelPacket] = []
        batch.reserveCapacity(64)
        // Yield between batches when the stack is draining at full speed.
        var drained = false
        for _ in 0 ..< 64 {
            let count = inputBuffer.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
            guard count > 4 else {
                drained = true
                break
            }
            let family = inputBuffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            guard family == UInt32(AF_INET) || family == UInt32(AF_INET6) else { continue }
            batch.append(TunnelPacket(payload: Data(inputBuffer[4 ..< count]), addressFamily: Int32(family)))
        }
        let ready = download.submit(batch, now: DispatchTime.now().uptimeNanoseconds)
        writeToDevice(ready)
        scheduleWakeup()
        if !drained, !downloadContinuationPending {
            downloadContinuationPending = true
            queue.async { [weak self] in
                guard let self else { return }
                self.downloadContinuationPending = false
                self.readDownload()
            }
        }
    }

    private func writeToEngine(_ packets: [TunnelPacket]) {
        guard socket >= 0 else { return }
        for packet in packets {
            var family = UInt32(bitPattern: packet.addressFamily).bigEndian
            withUnsafeMutablePointer(to: &family) { header in
                packet.payload.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    withUnsafeTemporaryAllocation(of: iovec.self, capacity: 2) { vectors in
                        vectors[0] = iovec(iov_base: header, iov_len: 4)
                        vectors[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: base), iov_len: bytes.count)
                        _ = writev(socket, vectors.baseAddress, 2)
                    }
                }
            }
        }
    }

    private func writeToDevice(_ packets: [TunnelPacket]) {
        guard !packets.isEmpty else { return }
        _ = flow.writePackets(packets.map(\.payload), withProtocols: packets.map { NSNumber(value: $0.addressFamily) })
    }

    private func drainPacingQueues() {
        guard !stopped else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        writeToEngine(upload.drain(now: now))
        writeToDevice(download.drain(now: now))
        scheduleWakeup()
    }

    private var scheduledWakeup: DispatchTime = .distantFuture

    private func scheduleWakeup() {
        let delay = min(upload.nextWakeup() ?? Int.max, download.nextWakeup() ?? Int.max)
        guard delay != Int.max else {
            if scheduledWakeup != .distantFuture {
                timer?.schedule(deadline: .distantFuture)
                scheduledWakeup = .distantFuture
            }
            return
        }
        let now = DispatchTime.now()
        let deadline = now + .nanoseconds(delay)
        if scheduledWakeup > now, scheduledWakeup <= deadline { return }
        scheduledWakeup = deadline
        timer?.schedule(deadline: deadline, leeway: .milliseconds(1))
    }
}

enum TunnelError: LocalizedError {
    case bridgeUnavailable, interrupted

    var errorDescription: String? {
        switch self {
        case .bridgeUnavailable: "無法啟動本機 VPN 的封包轉送。"
        case .interrupted: "本機 VPN 已停止。"
        }
    }
}
