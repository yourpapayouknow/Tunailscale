// 同一对机器仅保留一条已互选的双向TCP连接。
final class TSClipMesh {
    // 每条连接分别跟踪握手、序号与心跳。
    private final class Link {
        let pipe: TSClipPipe
        let outbound: Bool
        var gate = TSClipGate()
        var sent: UInt64 = 0
        var last = ProcessInfo.processInfo.systemUptime
        var ping = ProcessInfo.processInfo.systemUptime

        // 保存连接发起方向。
        init(_ connection: NWConnection, outbound: Bool) {
            pipe = TSClipPipe(connection)
            self.outbound = outbound
        }
    }

    private var own = ""
    private var peers = [String: TSClipPeer]()
    private var links = [String: Link]()
    private var retry = [String: Double]()
    private var listener: NWListener?
    private var listenAt = 0.0
    var onText: ((TSClipPeer, String) -> Void)?
    var onPair: (() -> Void)?
    private(set) var failed = false
    var paired: Set<String> {
        Set(links.compactMap { ip, link in link.gate.ready ? peers[ip]?.id : nil })
    }

    // 地址或身份变更时先取消旧连接，禁止向复用旧地址的新设备发送。
    func cfg(_ address: String, _ list: [TSClipPeer]) {
        let next = Dictionary(grouping: list, by: \.ip).compactMapValues { $0.count == 1 ? $0.first : nil }
        if own != address || next.isEmpty { stop() }
        guard !next.isEmpty else { return }
        for (ip, link) in links where peers[ip]?.id != next[ip]?.id {
            link.pipe.stop()
            retry[ip] = nil
        }
        own = address
        peers = next
        tick()
    }

    // 关闭双向收发和所有待处理的握手。
    func stop() {
        listener?.cancel()
        listener = nil
        for link in links.values { link.pipe.stop() }
        links.removeAll()
        peers.removeAll()
        retry.removeAll()
        own = ""
        failed = false
        listenAt = 0
    }

    // 只在自己的隧道地址监听，支持对方先发起连接。
    private func lstn() {
        guard let local = IPv4Address(own) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: TSClipWire.port)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            listener = l
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .failed, .waiting:
                    self.failed = true
                    l.cancel()
                    self.listener = nil
                case .ready: self.failed = false
                default: break
                }
            }
            l.newConnectionHandler = { [weak self, weak l] conn in
                guard let self, let l, self.listener === l,
                      case let .hostPort(.ipv4(remote), _) = conn.endpoint,
                      let ip = IPv4Address(remote.rawValue)?.debugDescription, self.peers[ip] != nil else {
                    conn.cancel()
                    return
                }
                // 两端同时拨号时保留地址字典序较小者发起的连接。
                if let old = self.links[ip] {
                    let ready: Bool
                    if case .ready = old.pipe.connection.state { ready = true } else { ready = false }
                    guard TSClipWire.takesInbound(own: self.own, remote: ip, outbound: old.outbound,
                                                  transportReady: ready) else { conn.cancel(); return }
                    old.pipe.stop()
                }
                self.open(conn, ip, false)
            }
            l.start(queue: .main)
        } catch { failed = true }
    }

    // 空闲心跳只传地址和零序号，离线重连不补发旧内容。
    func tick() {
        guard !peers.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if listener == nil && now >= listenAt {
            listenAt = now + 5
            lstn()
        }
        for (ip, _) in peers {
            if let link = links[ip] {
                if now - link.last > (link.gate.ready ? 35 : 6) {
                    link.pipe.stop()
                } else if now - link.ping >= 12 {
                    link.ping = now
                    link.pipe.snd(TSClipPacket(own, ip))
                }
            } else if now >= retry[ip, default: 0], let remote = IPv4Address(ip), let local = IPv4Address(own) {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .any)
                open(NWConnection(host: .ipv4(remote), port: TSClipWire.port, using: params), ip, true)
            }
        }
    }

    // 只向已选地址交换无正文握手，断开后解除会话。
    private func open(_ conn: NWConnection, _ ip: String, _ outbound: Bool) {
        let link = Link(conn, outbound: outbound)
        links[ip] = link
        link.pipe.onEnd = { [weak self, weak link] in
            guard let self, let link, self.links[ip] === link else { return }
            self.links[ip] = nil
            self.retry[ip] = ProcessInfo.processInfo.systemUptime + 3 + Double.random(in: 0...0.5)
        }
        link.pipe.onLine = { [weak self, weak link] data in
            guard let self, let link, self.links[ip] === link, let peer = self.peers[ip] else { return }
            let ready = link.gate.ready
            guard let msg = try? JSONDecoder().decode(TSClipPacket.self, from: data),
                  link.gate.rcpt(msg, from: ip, to: self.own) else { link.pipe.stop(); return }
            link.last = ProcessInfo.processInfo.systemUptime
            if !ready { self.onPair?() }
            if let text = msg.text { self.onText?(peer, text) }
        }
        link.pipe.start()
        link.pipe.snd(TSClipPacket(own, ip))
    }

    // 只有本机新复制的内容进入发送路径。
    func snd(_ text: String) {
        guard TSClipWire.vld(text) else { return }
        for (ip, link) in links where link.gate.ready {
            link.sent += 1
            link.pipe.snd(TSClipPacket(own, ip, n: link.sent, text: text))
        }
    }
}
