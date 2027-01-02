import NetworkExtension

enum VPNConnectionAction {
    case connect, disconnect

    init?(status: NEVPNStatus) {
        switch status {
        case .invalid, .disconnected: self = .connect
        case .connecting, .connected, .reasserting: self = .disconnect
        case .disconnecting: return nil
        @unknown default: return nil
        }
    }
}
