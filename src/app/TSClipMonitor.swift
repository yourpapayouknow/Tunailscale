// 复用收件进程，在主应用离开前台后保持已授权的点对点会话。
@MainActor
final class TSClipMonitor {
    private let mesh = TSClipMesh()
    private var queue = TSClipQueue()
    private var scope = ""
    private var selected = Set<String>()
    private var version = UUID()
    private var generation = UUID()
    private var baseline: Int?
    private var lastWrite = TSClipWriteGate()
    private let marker = "com.iwmei.tunailscale.clipboard.received"
    private var problem: String?
    private var token: Int32 = 0
    private var ipc: NWListener?
    private var clients = [UUID: TSClipPipe]()
    private var cycle: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // 主窗口锁保证只有一份收发服务。
    func start() {
        mesh.onPair = { [weak self] in
            guard let self, self.mesh.paired.count == 1 else { return }
            self.baseline = UIPasteboard.general.changeCount
        }
        mesh.onText = { [weak self] peer, text in self?.rcv(peer, text) }
        notify_register_dispatch(TSClipState.changed, &token, .main) { [weak self] _ in
            self?.reload()
        }
        srv()
        reload()
    }

    // 锁屏、切换账户和断开隧道时撤销旧会话。
    func pause(clear: Bool) {
        generation = UUID()
        cycle?.cancel()
        cycle = nil
        refresh?.cancel()
        refresh = nil
        mesh.stop()
        baseline = nil
        lastWrite.clear()
        problem = nil
        if clear {
            queue = TSClipQueue()
            scope = ""
            selected.removeAll()
            version = UUID()
        }
    }

    // 变更后立即废弃旧连接，随后才加载新的授权范围。
    func reload() {
        pause(clear: false)
        guard tsnlckd() else { return }
        let key = generation
        refresh = Task { [weak self] in
            while let self, key == self.generation, !Task.isCancelled {
                await self.sync(key)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    // 每次刷新向主隧道复核当前Profile、地址和可用设备。
    private func sync(_ key: UUID) async {
        guard let source = try? TSShareState.load(), source.socket == TSLocalAPI.defaultSocketPath(),
              source.account.isActive, !source.account.isExpired else { pause(clear: true); return }
        let next = source.account.clipScope
        if next != scope {
            queue = TSClipQueue()
            version = UUID()
            mesh.stop()
            scope = next
        }
        selected = TSClipState.ids(next)
        if selected.isEmpty {
            mesh.stop()
            cycle?.cancel()
            cycle = nil
            baseline = nil
            lastWrite.clear()
            return
        }
        let status = try? await TSLocalAPI.fetchStatus(socketPath: source.socket)
        let profiles = try? await TSLocalAPI.listProfiles(socketPath: source.socket)
        guard generation == key, tsnlckd() else { return }
        guard let status, status.backendState == "Running", !status.keyExpired,
              profiles?.contains(where: source.matches) == true, TSClipWire.addr(status.selfIp),
              valid() else {
            mesh.stop()
            queue = TSClipQueue()
            baseline = nil
            lastWrite.clear()
            version = UUID()
            problem = "连接不可用"
            return
        }
        if problem == "连接不可用" { problem = nil }
        let peers = status.peers.compactMap { peer -> TSClipPeer? in
            guard selected.contains(peer.nodeID), !peer.nodeID.isEmpty, peer.online,
                  TSClipWire.addr(peer.ip), peer.ip != status.selfIp else { return nil }
            return TSClipPeer(id: peer.nodeID, name: peer.displayName, ip: peer.ip)
        }
        mesh.cfg(status.selfIp, peers)
        if cycle == nil {
            cycle = Task { [weak self] in
                while let self, key == self.generation, !Task.isCancelled {
                    self.mesh.tick()
                    self.poll()
                    try? await Task.sleep(nanoseconds: self.mesh.paired.isEmpty ? 1_000_000_000 : 300_000_000)
                }
            }
        }
    }

    // 收发前再次核对开关与登录范围，避免异步状态回包越界。
    private func valid() -> Bool {
        guard tsnlckd(), let s = try? TSShareState.load(), s.socket == TSLocalAPI.defaultSocketPath(),
              s.account.clipScope == scope, s.account.isActive, !s.account.isExpired else { return false }
        return TSClipState.ids(scope) == selected
    }

    // 仅握手成功后检查变化，不读取启用前、重连前或锁屏时复制的内容。
    private func poll() {
        guard !mesh.paired.isEmpty, tsnlckd() else { baseline = nil; lastWrite.clear(); return }
        let board = UIPasteboard.general
        let count = board.changeCount
        guard let old = baseline else { baseline = count; return }
        guard old != count, valid(), let lease = try? TSAccountLease.acquire(exclusive: false) else { return }
        defer { lease.release() }
        baseline = count
        lastWrite.clear()
        guard !board.contains(pasteboardTypes: [marker]) else { return }
        queue.protect(now)
        guard board.hasStrings, !board.hasImages, !board.contains(pasteboardTypes: ["public.file-url"]) else { return }
        guard let body = board.string else { problem = "无法读取剪贴板"; return }
        guard board.changeCount == count, valid() else { return }
        guard TSClipWire.vld(body) else { problem = "文本为空或过长"; return }
        problem = nil
        queue.push(body, peer: nil, now: now) { true }
        version = UUID()
        mesh.snd(body)
    }

    // 来源取自已选节点；写回不调用发送逻辑。
    private func rcv(_ peer: TSClipPeer, _ body: String) {
        guard selected.contains(peer.id), valid(), let lease = try? TSAccountLease.acquire(exclusive: false) else { return }
        defer { lease.release() }
        poll()
        guard valid() else { return }
        // 同一已保留的远端值不再次写系统剪贴板，也不重复入队。
        let board = UIPasteboard.general
        if lastWrite.matches(body, count: board.changeCount, marked: board.contains(pasteboardTypes: [marker])) {
            return
        }
        var updated = queue
        updated.push(body, peer: peer, now: now) { self.write(body) }
        queue = updated
        version = UUID()
    }

    // 仅写本机，记录写入后的序号以抑制系统通知回环。
    private func write(_ body: String) -> Bool {
        let board = UIPasteboard.general
        let before = board.changeCount
        guard tsnlckd(), baseline == nil || baseline == before else { return false }
        if lastWrite.matches(body, count: before, marked: board.contains(pasteboardTypes: [marker])) { return true }
        board.setItems([["public.utf8-plain-text": body, marker: Data([1])]], options: [.localOnly: true])
        let after = board.changeCount
        baseline = after
        let ok = board.contains(pasteboardTypes: [marker]) && board.string == body && board.changeCount == after
        if ok { lastWrite.record(body, count: after) } else { lastWrite.clear() }
        problem = ok ? nil : "无法写入剪贴板"
        return ok
    }

    // 在应用组内建立仅供设置页查询的本机套接字。
    private func srv() {
        guard let endpoint = TSClipState.endpoint, case let .unix(path) = endpoint else { return }
        unlink(path)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = endpoint
        guard let listener = try? NWListener(using: params) else { return }
        ipc = listener
        listener.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.accept(conn) }
        }
        listener.start(queue: .main)
    }

    // 设置页请求与网络回包在同一主队列处理。
    private func accept(_ conn: NWConnection) {
        guard clients.count < 4 else { conn.cancel(); return }
        let id = UUID()
        let pipe = TSClipPipe(conn, limit: 4096)
        self.clients[id] = pipe
        pipe.onLine = { [weak self, weak pipe] data in
            guard let self, let pipe, let request = try? JSONDecoder().decode(TSClipRequest.self, from: data),
                  tsnlckd(), self.scope == request.scope, self.valid() else { pipe?.stop(); return }
            pipe.onLine = nil
            let response = self.reply(request)
            pipe.snd(response, end: true)
        }
        pipe.onEnd = { [weak self] in self?.clients[id] = nil }
        pipe.start()
        Task { [weak pipe] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            pipe?.stop()
        }
    }

    // 返回当前会话快照，恢复旧记录只改变本机剪贴板。
    private func reply(_ request: TSClipRequest) -> TSClipSnapshot {
        if request.clear {
            queue.clr()
            version = UUID()
        }
        if let id = request.restore {
            if let item = queue.items.first(where: { $0.id == id }) {
                baseline = UIPasteboard.general.changeCount
                if write(item.text) { queue.protect(now) }
            } else { problem = "记录已过期" }
        }
        return TSClipSnapshot(version: version, paired: mesh.paired,
            items: request.version == version ? nil : queue.items,
            error: mesh.failed ? "监听端口不可用" : problem)
    }
}
