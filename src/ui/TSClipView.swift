// 剪贴板共享页，按账户选择设备，查看内存队列。
struct TSClipView: View {
    @ObservedObject var viewModel: TSViewModel
    @Environment(\.scenePhase) private var phase
    @State private var selected = Set<String>()
    @State private var paired = Set<String>()
    @State private var items = [TSClipItem]()
    @State private var version: UUID?
    @State private var pipe: TSClipPipe?
    @State private var fault: String?
    @State private var detail: UUID?
    @State private var copied: UUID?
    private var scope: String {
        guard phase == .active, viewModel.isConnected, !viewModel.isAuthenticating,
              let account = viewModel.activeAccount, !account.isExpired else { return "" }
        return account.clipScope
    }

    var body: some View {
        List {
            Section(header: Text(TSLocalization.tr("Devices"))) {
                if scope.isEmpty || viewModel.peers.isEmpty {
                    Text(TSLocalization.tr(scope.isEmpty ? "Not Connected" : "No devices"))
                        .foregroundColor(TSTheme.textSecondary)
                } else {
                    ForEach(viewModel.orderedPeers, id: \.nodeID) { peer in row(peer) }
                }
                if let fault {
                    Text(fault).font(TSTheme.detailFont).foregroundColor(TSTheme.warning)
                }
            }
            Section(header: HStack {
                Text(TSLocalization.tr("History"))
                Spacer()
                if !items.isEmpty {
                    Button { load(clear: true) } label: {
                        Label(TSLocalization.tr("Clear"), systemImage: "trash").tsIcon()
                    }
                }
            }) {
                if items.isEmpty {
                    Text(TSLocalization.tr("No history")).foregroundColor(TSTheme.textSecondary)
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TSScrollText(text: item.name.isEmpty ? TSLocalization.tr("This device") : item.name, font: TSTheme.detailFont)
                            Text(item.at, format: .dateTime.hour().minute().second()).font(TSTheme.monoFont)
                            if item.held { Text(TSLocalization.tr("Saved only")).foregroundColor(TSTheme.warning) }
                            Button { load(restore: item.id) } label: {
                                Label(TSLocalization.tr(copied == item.id ? "Copied" : "Copy"),
                                      systemImage: copied == item.id ? "checkmark" : "doc.on.doc").tsIcon()
                            }.buttonStyle(.borderless)
                        }
                        .font(TSTheme.detailFont).foregroundColor(TSTheme.textSecondary)
                        Button { detail = detail == item.id ? nil : item.id } label: {
                            if detail == item.id {
                                Text(verbatim: item.text).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                TSScrollText(text: String(item.text.prefix(160)).replacingOccurrences(of: "\n", with: " "))
                            }
                        }
                        .buttonStyle(.plain).frame(minHeight: 44)
                    }
                    .privacySensitive()
                }
            }
        }
        .tsList()
        .navigationTitle(TSLocalization.tr("Clipboard"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                TSInfoButton(title: TSLocalization.tr("How it works"), message: TSLocalization.isChinese
                    ? "双方都打开后，自动共享新复制的纯文本，包括密码和验证码。单端开启只准备接收。冲突内容仅入队，点文字可展开，复制记录不会转发。最近20条仅存内存，断开或切换账户时清空。"
                    : "Both devices must opt in. Newly copied text, including passwords, syncs automatically. Conflicts stay in history. Tap to expand. Copying a record never forwards it. The last 20 items stay in memory until disconnection or an account change.")
            }
        }
        .task(id: scope) {
            reset()
            guard !scope.isEmpty else { return }
            selected = TSClipState.ids(scope)
            while !Task.isCancelled {
                if pipe == nil { load() }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onDisappear { reset() }
    }

    // 设备离线时仍允许提前设置或撤销授权。
    private func row(_ peer: TSTailscalePeer) -> some View {
        let id = peer.nodeID
        let on = selected.contains(id)
        let label = paired.contains(id) ? "Paired" : peer.online ? "Receiving" : "Offline"
        return Toggle(isOn: Binding(get: { on }, set: { enabled in
            var next = selected
            if enabled { next.insert(id) } else { next.remove(id) }
            do {
                try TSClipState.set(next, scope: scope)
                selected = next
                paired.remove(id)
                fault = nil
            } catch { fault = error.localizedDescription }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                TSPeerRow(peer: peer)
                if on {
                    Text(TSLocalization.tr(label)).font(TSTheme.detailFont)
                        .foregroundColor(paired.contains(id) ? TSTheme.accent : TSTheme.textSecondary)
                        .padding(.leading, 40)
                }
            }
        }
        .disabled(id.isEmpty || !TSClipWire.addr(peer.ip) && !on)
        .accessibilityIdentifier("clipboard." + id)
    }

    // 旧账户快照不保留在已退出的页面上。
    private func reset() {
        pipe?.stop()
        pipe = nil
        selected = []
        paired = []
        items = []
        version = nil
        copied = nil
        detail = nil
        fault = nil
    }

    // 设置页向收件进程索取增量快照，并校验账户和请求代次。
    private func load(clear: Bool = false, restore: UUID? = nil) {
        guard let endpoint = TSClipState.endpoint, !scope.isEmpty else { return }
        pipe?.stop()
        let req = TSClipRequest(scope: scope, version: version, clear: clear, restore: restore)
        let channel = TSClipPipe(NWConnection(to: endpoint, using: .tcp), limit: TSClipWire.frame * 21)
        pipe = channel
        channel.onEnd = { [weak channel] in
            guard let channel, pipe === channel else { return }
            pipe = nil
            paired = []
            if !selected.isEmpty { fault = TSLocalization.tr("Unavailable") }
        }
        channel.onLine = { [weak channel] data in
            guard let channel, pipe === channel, req.scope == scope,
                  let result = try? JSONDecoder().decode(TSClipSnapshot.self, from: data) else { return }
            pipe = nil
            channel.stop()
            fault = result.error
            paired = result.paired.intersection(selected)
            if let list = result.items { items = list }
            version = result.version
            if let restore, result.error == nil { copied = restore }
        }
        channel.start()
        channel.snd(req)
        Task { [weak channel] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            channel?.stop()
        }
    }
}
