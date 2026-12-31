// Direct-only relay adapted from TraceVPN/Providers/LocalSocks5SessionHandler.swift.
import Darwin
import Foundation
import NIOCore
import NIOTransportServices

final class Socks5SessionHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum State {
        case greeting, authenticating, request, connecting, udpAssociating, relaying, udpAssociated, closing
    }

    private enum UDPAssociateSetupResult {
        case success(relay: Socks5UDPRelay, endpoint: Socks5UDPRelay.Endpoint)
        case failure
    }

    private static let udpAssociateSetupQueue = DispatchQueue(label: "trace-limiter.udp-setup", qos: .utility)
    private let group: NIOTSEventLoopGroup
    private let username: [UInt8]
    private let password: [UInt8]
    private var state: State = .greeting
    private var buffer = ByteBuffer()
    private var remoteChannel: Channel?
    private var udpRelay: Socks5UDPRelay?
    private var handshakeDeadline: Scheduled<Void>?

    init(group: NIOTSEventLoopGroup, username: String, password: String) {
        self.group = group
        self.username = Array(username.utf8)
        self.password = Array(password.utf8)
    }

    func channelActive(context: ChannelHandlerContext) {
        handshakeDeadline = context.eventLoop.scheduleTask(in: .seconds(12)) { [weak self, weak context] in
            if let self, let context { self.closeConnection(context: context) }
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var inbound = unwrapInboundIn(data)
        switch state {
        case .relaying:
            guard let remoteChannel, remoteChannel.isActive else {
                closeConnection(context: context)
                return
            }
            remoteChannel.writeAndFlush(inbound, promise: nil)
        case .udpAssociating, .udpAssociated, .closing:
            return
        case .greeting, .authenticating, .request, .connecting:
            guard buffer.readableBytes + inbound.readableBytes <= 65_536 else {
                closeConnection(context: context)
                return
            }
            buffer.writeBuffer(&inbound)
            processBufferedData(context: context)
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        remoteChannel?.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        closePeers()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        closeConnection(context: context)
    }

    private func processBufferedData(context: ChannelHandlerContext) {
        while true {
            switch state {
            case .greeting:
                switch parseGreeting() {
                case .needMoreData: return
                case .value(true):
                    writeBytes([0x05, 0x02], context: context)
                    state = .authenticating
                case .invalid, .value(false):
                    writeBytes([0x05, 0xFF], context: context)
                    closeConnection(context: context)
                    return
                }
            case .authenticating:
                switch parseAuthentication() {
                case .needMoreData: return
                case .value(true):
                    writeBytes([0x01, 0x00], context: context)
                    state = .request
                case .invalid, .value(false):
                    writeBytes([0x01, 0x01], context: context)
                    closeConnection(context: context)
                    return
                }
            case .request:
                switch parseRequest() {
                case .needMoreData: return
                case .value(let request):
                    if request.command == .connect {
                        state = .connecting
                        connectToUpstream(request: request, context: context)
                    } else {
                        handleUDPAssociate(request: request, context: context)
                    }
                case .commandNotSupported:
                    sendReply(.commandNotSupported, context: context)
                    closeConnection(context: context)
                case .addressTypeNotSupported:
                    sendReply(.addressTypeNotSupported, context: context)
                    closeConnection(context: context)
                case .generalFailure:
                    sendReply(.generalFailure, context: context)
                    closeConnection(context: context)
                }
                return
            case .connecting, .udpAssociating, .relaying, .udpAssociated, .closing:
                return
            }
        }
    }

    private func parseAuthentication() -> ParseResult<Bool> {
        var request = buffer
        guard let version = request.readInteger(as: UInt8.self),
              let usernameLength = request.readInteger(as: UInt8.self) else { return .needMoreData }
        guard version == 0x01 else { return .invalid }
        guard let user = request.readBytes(length: Int(usernameLength)),
              let passwordLength = request.readInteger(as: UInt8.self),
              let pass = request.readBytes(length: Int(passwordLength)) else { return .needMoreData }
        buffer = request
        return .value(user == username && pass == password)
    }

    private func connectToUpstream(request: Socks5Request, context: ChannelHandlerContext) {
        let client = context.channel
        let bootstrap = NIOTSConnectionBootstrap(group: group)
            .connectTimeout(.seconds(8))
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { channel in
                channel.pipeline.addHandler(Socks5RemoteRelayHandler(clientChannel: client))
            }
        bootstrap.connect(host: request.address.host, port: Int(request.port)).hop(to: context.eventLoop)
            .whenComplete { [weak self, weak context] result in
                guard let self, let context, self.state == .connecting else {
                    if case let .success(channel) = result { channel.close(promise: nil) }
                    return
                }
                switch result {
                case let .success(channel):
                    self.remoteChannel = channel
                    self.state = .relaying
                    self.handshakeDeadline?.cancel()
                    self.sendReply(.succeeded, context: context)
                    channel.setOption(ChannelOptions.autoRead, value: client.isWritable).whenFailure { _ in }
                    if let remaining = self.buffer.readSlice(length: self.buffer.readableBytes), remaining.readableBytes > 0 {
                        channel.writeAndFlush(remaining, promise: nil)
                    }
                    self.buffer.clear()
                case .failure:
                    self.sendReply(.generalFailure, context: context)
                    self.closeConnection(context: context)
                }
            }
    }

    private func handleUDPAssociate(request: Socks5Request, context: ChannelHandlerContext) {
        guard state == .request else { return }
        state = .udpAssociating
        let preferredType: Socks5AddressType = request.address.type == .ipv6 ? .ipv6 : .ipv4
        Self.udpAssociateSetupQueue.async { [weak self, weak context] in
            guard let self, let context else { return }
            let result = self.makeUDPAssociateRelay(preferredType: preferredType)
            context.eventLoop.execute {
                guard self.state == .udpAssociating else {
                    if case let .success(relay, _) = result {
                        relay.stop()
                    }
                    return
                }

                switch result {
                case let .success(relay, endpoint):
                    self.udpRelay = relay
                    self.state = .udpAssociated
                    self.handshakeDeadline?.cancel()
                    self.buffer.clear()
                    self.sendReply(
                        .succeeded,
                        bindAddress: Socks5Address(type: endpoint.addressType, host: endpoint.host),
                        bindPort: endpoint.port,
                        context: context
                    )
                case .failure:
                    self.sendReply(.generalFailure, context: context)
                    self.closeConnection(context: context)
                }
            }
        }
    }


    private func makeUDPAssociateRelay(preferredType: Socks5AddressType) -> UDPAssociateSetupResult {
        let relay = Socks5UDPRelay(group: group, bindAddressType: preferredType)
        if let endpoint = try? relay.start() { return .success(relay: relay, endpoint: endpoint) }
        if preferredType == .ipv6 {
            let fallback = Socks5UDPRelay(group: group, bindAddressType: .ipv4)
            if let endpoint = try? fallback.start() { return .success(relay: fallback, endpoint: endpoint) }
        }
        return .failure
    }

    private func closePeers() {
        state = .closing
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        remoteChannel?.close(promise: nil)
        remoteChannel = nil
        udpRelay?.stop()
        udpRelay = nil
    }

    private func parseGreeting() -> ParseResult<Bool> {
        guard buffer.readableBytes >= 2 else {
            return .needMoreData
        }

        guard let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
              let methodsCount = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self)
        else {
            return .invalid
        }

        guard version == 0x05 else {
            return .invalid
        }

        let totalLength = 2 + Int(methodsCount)
        guard buffer.readableBytes >= totalLength else {
            return .needMoreData
        }

        _ = buffer.readInteger(as: UInt8.self)
        _ = buffer.readInteger(as: UInt8.self)
        guard let methods = buffer.readBytes(length: Int(methodsCount)) else {
            return .invalid
        }

        return .value(methods.contains(0x02))
    }

    private func parseRequest() -> Socks5RequestParseResult {
        guard buffer.readableBytes >= 4 else {
            return .needMoreData
        }

        guard let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
              let commandRaw = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
              buffer.getInteger(at: buffer.readerIndex + 2, as: UInt8.self) == 0,
              let atypRaw = buffer.getInteger(at: buffer.readerIndex + 3, as: UInt8.self)
        else {
            return .generalFailure
        }

        guard version == 0x05 else {
            return .generalFailure
        }

        guard let command = Socks5Command(rawValue: commandRaw) else {
            // RFC 1928 §6 REP 0x07: Command not supported.
            _ = buffer.readSlice(length: buffer.readableBytes)
            return .commandNotSupported
        }

        guard let atyp = Socks5AddressType(rawValue: atypRaw) else {
            // RFC 1928 §6 REP 0x08: Address type not supported.
            _ = buffer.readSlice(length: buffer.readableBytes)
            return .addressTypeNotSupported
        }

        let checkpoint = buffer

        _ = buffer.readInteger(as: UInt8.self) // version
        _ = buffer.readInteger(as: UInt8.self) // command
        _ = buffer.readInteger(as: UInt8.self) // reserved
        _ = buffer.readInteger(as: UInt8.self) // atyp

        guard let address = readAddress(type: atyp) else {
            buffer = checkpoint
            return .needMoreData
        }

        guard let portHigh = buffer.readInteger(as: UInt8.self),
              let portLow = buffer.readInteger(as: UInt8.self)
        else {
            buffer = checkpoint
            return .needMoreData
        }

        let port = UInt16(portHigh) << 8 | UInt16(portLow)
        return .value(Socks5Request(command: command, address: address, port: port))
    }

    private func readAddress(type: Socks5AddressType) -> Socks5Address? {
        switch type {
        case .ipv4:
            guard let bytes = buffer.readBytes(length: 4) else { return nil }
            let host = bytes.map(String.init).joined(separator: ".")
            return Socks5Address(type: .ipv4, host: host)
        case .domain:
            guard let length = buffer.readInteger(as: UInt8.self) else { return nil }
            guard let bytes = buffer.readBytes(length: Int(length)),
                  let host = String(bytes: bytes, encoding: .utf8)
            else {
                return nil
            }
            return Socks5Address(type: .domain, host: host)
        case .ipv6:
            guard let bytes = buffer.readBytes(length: 16) else { return nil }
            guard let host = Self.ipv6String(from: bytes) else { return nil }
            return Socks5Address(type: .ipv6, host: host)
        }
    }

    private func sendReply(
        _ reply: Socks5Reply,
        bindAddress: Socks5Address = Socks5Address(type: .ipv4, host: "0.0.0.0"),
        bindPort: UInt16 = 0,
        context: ChannelHandlerContext
    ) {
        guard let addressBytes = encodeAddress(bindAddress) else {
            writeBytes([0x05, Socks5Reply.generalFailure.rawValue, 0x00, Socks5AddressType.ipv4.rawValue, 0, 0, 0, 0, 0, 0], context: context)
            return
        }

        var bytes: [UInt8] = [0x05, reply.rawValue, 0x00, bindAddress.type.rawValue]
        bytes.append(contentsOf: addressBytes)
        bytes.append(UInt8((bindPort >> 8) & 0xFF))
        bytes.append(UInt8(bindPort & 0xFF))
        writeBytes(bytes, context: context)
    }

    private func encodeAddress(_ address: Socks5Address) -> [UInt8]? {
        switch address.type {
        case .ipv4:
            return Self.ipv4Bytes(from: address.host)
        case .domain:
            guard let data = address.host.data(using: .utf8), data.count <= 255 else {
                return nil
            }
            return [UInt8(data.count)] + Array(data)
        case .ipv6:
            return Self.ipv6Bytes(from: address.host)
        }
    }

    private func writeBytes(_ bytes: [UInt8], context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }

    private func closeConnection(context: ChannelHandlerContext) {
        closePeers()
        context.close(promise: nil)
    }

    static func ipv4Bytes(from host: String) -> [UInt8]? {
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr.s_addr) { Array($0) }
    }

    static func ipv6Bytes(from host: String) -> [UInt8]? {
        var addr = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr.__u6_addr.__u6_addr8) { Array($0) }
    }

    static func ipv6String(from bytes: [UInt8]) -> String? {
        guard bytes.count == 16 else { return nil }
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr.__u6_addr.__u6_addr8) { destination in
            destination.copyBytes(from: bytes)
        }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &output, socklen_t(output.count)) != nil else {
            return nil
        }
        return String(cString: output)
    }
}
