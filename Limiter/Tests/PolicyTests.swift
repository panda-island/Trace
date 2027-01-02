import Foundation
import NetworkExtension

@main
enum PolicyTests {
    static func main() {
        verifyVPNConnectionActions()
        let defaults = LimiterSettings(configuration: nil)
        precondition(defaults.download == 5 && defaults.upload == 5)
        precondition(LimiterSettings(configuration: ["downloadMbps": Double.infinity]) == defaults)
        let custom = LimiterSettings(download: 8, upload: 2.5)
        precondition(LimiterSettings(configuration: custom.configuration) == custom)

        func classify(_ dataSIM: String?, _ tech: [String: String]) -> AccessNetwork {
            .cellular(dataService: dataSIM, technologies: tech, lte: "LTE", fiveG: ["NR", "NRNSA"])
        }
        precondition(classify("data", ["data": "LTE", "voice": "NR"]) == .lte)
        precondition(classify("data", ["data": "NRNSA", "voice": "LTE"]) == .fiveG)
        precondition(classify(nil, ["only": "NR"]) == .fiveG)
        precondition(classify(nil, ["left": "LTE", "right": "NR"]) == .unidentifiedCellular)
        precondition(classify("data", ["voice": "LTE"]) == .unidentifiedCellular)
        precondition(classify("data", ["data": "WCDMA"]) == .otherCellular)

        let packet = TunnelPacket(payload: Data(repeating: 0, count: 1250), addressFamily: 2)
        let backlog = Array(repeating: packet, count: 1000)
        var upload = PacketPacer()
        var download = PacketPacer()
        upload.setRate(1, now: 0)
        download.setRate(5, now: 0)
        precondition(upload.submit(backlog, now: 0).count == 1)
        precondition(download.submit(backlog, now: 0).count == 5)
        precondition(upload.nextWakeup() == 8_000_000)
        precondition(upload.drain(now: 8_000_000).count == 1)
        precondition(download.drain(now: 8_000_000).count == 4)
        upload.setRate(nil, now: 9_000_000)
        precondition(upload.submit([packet], now: 9_000_000).count == 25)
        precondition(!upload.hasBacklog && upload.nextWakeup() == nil)
        precondition(upload.submit(backlog, now: 10_000_000).count == backlog.count)

        var slow = PacketPacer()
        slow.setRate(0.1, now: 0)
        precondition(slow.submit(backlog, now: 0).count == 1)
        precondition(slow.nextWakeup() == 80_000_000)
        precondition(slow.drain(now: 79_000_000).isEmpty)
        precondition(slow.drain(now: 80_000_000).count == 1)
        print("Trace Limiter policy and pacing checks passed.")
    }

    private static func verifyVPNConnectionActions() {
        precondition(VPNConnectionAction(status: .invalid) == .connect)
        precondition(VPNConnectionAction(status: .disconnected) == .connect)
        precondition(VPNConnectionAction(status: .connecting) == .disconnect)
        precondition(VPNConnectionAction(status: .connected) == .disconnect)
        precondition(VPNConnectionAction(status: .reasserting) == .disconnect)
        precondition(VPNConnectionAction(status: .disconnecting) == nil)
    }
}
