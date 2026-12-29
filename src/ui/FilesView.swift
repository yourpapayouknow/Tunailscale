// Taildrop 原生文件选择、预览与导出入口
import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct FilesView: View {
    @ObservedObject var viewModel: TSViewModel
    var sourceURL: URL? = nil
    @ObservedObject private var transfer: TSFileTransfer
    @State private var target: TSTailscalePeer?
    @State private var importing = false
    @State private var folder = false
    @State private var preview: URL?
    @State private var sharing: URL?
    @State private var deleting: URL?
    @State private var cleaning: URL?
    @State private var retryFolder: URL?
    @State private var visible = false
    @State private var batch: TSDropBatch?
    @State private var checking = false
    @State private var token: Int32 = -1

    // 文件页和“打开方式”共用主应用的传输任务。
    @MainActor init(viewModel: TSViewModel, sourceURL: URL? = nil) {
        self.viewModel = viewModel
        self.sourceURL = sourceURL
        transfer = viewModel.fileTransfer
    }

    var body: some View {
        List {
            Section {
                Label { TSScrollText(text: viewModel.activeAccount?.name ?? "请先登录") } icon: { Image(systemName: "person.crop.circle") }
            }
            if transfer.busy || viewModel.isAuthenticating {
                Section {
                    if transfer.busy { TSFileProgressView(transfer: transfer) }
                    else { ProgressView("正在准备文件服务") }
                    if transfer.busy { Button("取消传输", role: .destructive) { transfer.cancel() } }
                }
            }
            TSFileRetry(transfer: transfer, peers: viewModel.isConnected ? viewModel.peers : []).disabled(viewModel.isAuthenticating)
            Section(header: Text("发送到")) {
                if let sourceURL = sourceURL { Text(sourceURL.lastPathComponent).foregroundColor(TSTheme.textSecondary) }
                ForEach(viewModel.peers.filter { $0.taildropAvailable }, id: \.nodeID) { peer in
                    Group {
                        if let sourceURL {
                            Button { transfer.send([sourceURL], to: peer) } label: { TSFilePeerLabel(peer: peer) }
                        } else {
                            Menu {
                                Button("选取文件") { pck(peer, folder: false) }
                                Button("选取文件夹") { pck(peer, folder: true) }
                            } label: { TSFilePeerLabel(peer: peer) }
                        }
                    }
                    .font(TSTheme.menuFont)
                    .disabled(!peer.canSend || transfer.busy || viewModel.isAuthenticating || !viewModel.isConnected)
                }
                if !viewModel.peers.contains(where: { $0.taildropAvailable }) { Text("暂无可发送设备").foregroundColor(TSTheme.textSecondary) }
            }
            Section(header: Text("已接收")) {
                Button { rqst() } label: {
                    Label("接收文件", systemImage: "arrow.down.to.line").font(TSTheme.menuFont)
                }.disabled(checking || transfer.busy || viewModel.isAuthenticating || !viewModel.isConnected)
                ForEach(transfer.files, id: \.self) { url in
                    Button { preview = vrfy(url) } label: {
                        Label { TSScrollText(text: url.lastPathComponent) } icon: { Image(systemName: "doc") }
                            .foregroundColor(TSTheme.textPrimary)
                    }
                    .disabled(transfer.busy)
                    .swipeActions {
                        Button(role: .destructive) { deleting = url } label: { Label("删除", systemImage: "trash") }
                        Button { sharing = vrfy(url) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    }
                }
                if transfer.files.isEmpty { Text("暂无文件").foregroundColor(TSTheme.textSecondary) }
            }
            if !transfer.incomplete.isEmpty {
                Section(header: Text("未完成")) {
                    ForEach(transfer.incomplete, id: \.self) { url in
                        Menu {
                            Button("恢复并重试") { rstr(url) }
                            Button("清理残留", role: .destructive) { cleaning = url }
                        } label: {
                            Label { TSScrollText(text: transfer.ttl(url)) } icon: { Image(systemName: "ellipsis.circle") }
                        }.disabled(transfer.busy || viewModel.isAuthenticating)
                    }
                }
            }
        }
        .disabled(batch != nil || checking)
        .accessibilityHidden(batch != nil)
        .tsList()
        .navigationTitle("文件传输")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            visible = true
            rld()
            notify_register_dispatch(TSDropBatch.changed, &token, .main) { _ in
                if visible && !transfer.busy { transfer.reload() }
            }
        }
        .onDisappear {
            visible = false
            if token >= 0 { notify_cancel(token); token = -1 }
            batch = nil
        }
        .onChange(of: viewModel.activeAccount) { _ in
            preview = nil
            sharing = nil
            deleting = nil
            cleaning = nil
            target = nil
            rld()
        }
        .onChange(of: viewModel.isConnected) { connected in
            if connected && visible { rld() }
            else { batch = nil }
        }
        .overlay {
            if let offer = batch {
                TSDropCard(files: offer.files) { accept in
                    guard batch != nil else { return }
                    batch = nil
                    transfer.rslv(offer, accept: accept, retry: retryFolder)
                    retryFolder = nil
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: folder ? [.folder] : [.data], allowsMultipleSelection: !folder) { result in
            defer { target = nil }
            guard let target else { return }
            guard viewModel.isConnected, let peer = viewModel.peers.first(where: { $0.nodeID == target.nodeID && $0.canSend }) else {
                transfer.message = "设备已不可用"
                return
            }
            do { transfer.send(try result.get(), to: peer) }
            catch { transfer.message = error.localizedDescription }
        }
        .quickLookPreview($preview)
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            if let url = sharing { FileShare(url: url) }
        }
        .confirmationDialog("清理本批残留？", isPresented: Binding(get: { cleaning != nil }, set: { if !$0 { cleaning = nil } }), titleVisibility: .visible) {
            if let url = cleaning { Button("清理残留", role: .destructive) { transfer.clnr(url); cleaning = nil } }
            Button("取消", role: .cancel) { cleaning = nil }
        } message: { Text("未恢复的本地副本将被删除，已保存的文件和后台收件箱不受影响。") }
        .confirmationDialog("删除后无法恢复", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            if let url = deleting { Button("删除文件", role: .destructive) { transfer.delete(url); deleting = nil } }
            Button("取消", role: .cancel) { deleting = nil }
        }
        .alert("文件传输", isPresented: Binding(get: { transfer.message != nil && transfer.received == nil }, set: { if !$0 { transfer.message = nil } })) {
            Button("确定", role: .cancel) { transfer.message = nil }
        } message: { Text(transfer.message ?? "") }
    }

    // 记录选取模式与目标节点，由系统选择器提供安全作用域。
    private func pck(_ peer: TSTailscalePeer, folder: Bool) {
        target = peer
        self.folder = folder
        importing = true
    }

    // 交给系统预览或分享之前拒绝失效的列表记录。
    private func vrfy(_ url: URL) -> URL? {
        guard transfer.vrfy(url, for: viewModel.activeAccount) else {
            transfer.reload()
            transfer.message = "文件已变更，请重新选择"
            return nil
        }
        return url
    }

    // 进入页面或切换账户仅刷新已保存的文件。
    private func rld() {
        batch = nil
        retryFolder = nil
        transfer.configure(account: viewModel.activeAccount, socketPath: TSLocalAPI.activeSocketPath(), downloads: TSDropBatch.downloads, history: TSDropBatch.history)
    }

    // 优先恢复本地完整文件，只为缺失或残缺项重新请求确认。
    private func rstr(_ folder: URL) {
        do {
            let missing = try transfer.rstr(folder)
            guard !missing.isEmpty else { return }
            guard viewModel.isConnected else { transfer.message = "请连接后重试剩余文件"; return }
            rqst(matching: missing, from: folder)
        } catch { transfer.message = error.localizedDescription }
    }

    // 手动检查和重试共用确认窗口。
    private func rqst(matching: [TSDropFile]? = nil, from folder: URL? = nil) {
        guard !checking, !transfer.busy, let account = viewModel.activeAccount else { return }
        viewModel.prepareFileTransfer { error in
            guard visible, viewModel.activeAccount?.id == account.id else { return }
            if let error = error { transfer.message = error.localizedDescription; return }
            rld()
            checking = true
            Task { @MainActor in
                defer { checking = false }
                do {
                    let state = TSShareState(account: account, socket: TSLocalAPI.activeSocketPath())
                    let offer = try await TSDropBatch.rqst(state, wait: false, matching: matching)
                    guard visible, viewModel.isConnected, viewModel.activeAccount?.id == account.id else { return }
                    if offer == nil, matching != nil { transfer.message = "剩余文件需对方重新发送" }
                    retryFolder = folder
                    batch = offer
                } catch { if visible { transfer.message = error.localizedDescription } }
            }
        }
    }
}

// 通过系统分享面板导出文件
struct FileShare: UIViewControllerRepresentable {
    let url: URL
    var completion: (() -> Void)? = nil
    // 原生面板完成或取消时交回展示状态
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completion?() }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
