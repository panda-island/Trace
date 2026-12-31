import Dispatch
import Foundation

struct TunnelPacket {
    let payload: Data
    let addressFamily: Int32
}

/// A bounded FIFO and token bucket. The caller drains both directions on a shared queue.
struct PacketPacer {
    private static let maximumBacklog = 512 * 1024
    private static let maximumPackets = 1024
    private static let largestPacket = 1500.0

    private var packets: [TunnelPacket] = []
    private var head = 0
    private var queuedBytes = 0
    private var bytesPerSecond: Double?
    private var burst = largestPacket
    private var allowance = largestPacket
    private var lastTick: UInt64 = 0

    var hasBacklog: Bool { head < packets.count }

    mutating func setRate(_ mbps: Double?, now: UInt64) {
        let newRate = mbps.map { $0 * 125_000 }
        guard bytesPerSecond != newRate else { return }
        bytesPerSecond = newRate
        burst = max(Self.largestPacket, (newRate ?? 0) * 0.01)
        allowance = burst
        lastTick = now
    }

    mutating func submit(_ incoming: [TunnelPacket], now: UInt64) -> [TunnelPacket] {
        guard let bytesPerSecond else { return drain(now: now) + incoming }
        let limit = min(Self.maximumBacklog, max(Int(Self.largestPacket), Int(bytesPerSecond * 0.25)))
        var ready = drain(now: now)
        for packet in incoming {
            let size = packet.payload.count
            guard size > 0, size <= Int(Self.largestPacket) else { continue }
            if !hasBacklog, Double(size) <= allowance {
                ready.append(packet)
                allowance -= Double(size)
            } else if queuedBytes + size <= limit, packets.count - head < Self.maximumPackets {
                packets.append(packet)
                queuedBytes += size
            }
        }
        return ready
    }

    mutating func drain(now: UInt64) -> [TunnelPacket] {
        guard let bytesPerSecond else {
            guard hasBacklog else { return [] }
            let ready = Array(packets[head...])
            packets.removeAll(keepingCapacity: true)
            queuedBytes = 0
            head = 0
            return ready
        }
        let elapsed = now >= lastTick ? Double(now - lastTick) / 1_000_000_000 : 0
        allowance = min(burst, allowance + elapsed * bytesPerSecond)
        lastTick = now
        var ready: [TunnelPacket] = []
        while hasBacklog {
            let packet = packets[head]
            let size = packet.payload.count
            guard Double(size) <= allowance else { break }
            allowance -= Double(size)
            queuedBytes -= size
            ready.append(packet)
            head += 1
        }
        if !hasBacklog {
            packets.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 128, head >= packets.count / 2 {
            packets.removeFirst(head)
            head = 0
        }
        return ready
    }

    /// Nanoseconds until the first pending packet can be sent, coalesced into at least one 8 ms batch.
    func nextWakeup() -> Int? {
        guard let bytesPerSecond, hasBacklog else { return nil }
        let needed = max(0, Double(packets[head].payload.count) - allowance)
        return max(8_000_000, Int((needed / bytesPerSecond * 1_000_000_000).rounded(.up)))
    }
}
