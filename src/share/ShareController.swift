// 系统分享扩展直接选设备传输，不使用非官方方式跳转包含 App
import UIKit
import SwiftUI
import UniformTypeIdentifiers
import Combine

@objc(ShareController)
final class ShareController: UIViewController {
    private let state = SharePanelState()
    private let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ts-share-\(UUID().uuidString)")
    private var staging: URL { workspace.appendingPathComponent("Taildrop", isDirectory: true) }
    private var closed = false
    private lazy var transfer = TSFileTransfer(executable: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tailscale").path)

    // 逐个保存系统提供的文件，整批就绪后才允许选择接收设备
    override func viewDidLoad() {
        super.viewDidLoad()
        state.staging = staging
        state.refresh = { [weak self] in await self?.loadAccount() }
        let panel = UIHostingController(rootView: SharePanel(state: state, transfer: transfer) { [weak self] in self?.close() })
        addChild(panel)
        panel.view.frame = view.bounds
        panel.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(panel.view)
        panel.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else { state.error = "没有可分享的文件"; return }
        Task { [weak self] in
            guard let self else { return }
            do {
                var files: [URL] = []
                for provider in providers {
                    guard !closed else { return }
                    files.append(try await Self.stg(provider, in: staging))
                    guard !closed else { try? FileManager.default.removeItem(at: workspace); return }
                }
                state.files = files
                await loadAccount()
            } catch {
                if closed { try? FileManager.default.removeItem(at: workspace) }
                else { state.error = error.localizedDescription }
            }
        }
    }

    // 在提供方回收临时文件前完成复制，遇到重名保留两份。
    nonisolated private static func stg(_ provider: NSItemProvider, in staging: URL) async throws -> URL {
        let types = TSShareImage.candidates(provider.registeredTypeIdentifiers)
        let image = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) || !types.isEmpty
        var imageFile = image
        // 文件 URL 优先保留原文件，但先验证图片内容；截图 URL 有时指向 bplist 标注归档。
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do {
                return try await withCheckedThrowingContinuation { result in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                        do {
                            if let error { throw error }
                            guard let url = item as? URL else { throw TSShareState.failure("无法读取分享文件") }
                            result.resume(returning: try copy(url, in: staging, image: image || TSShareImage.isRasterName(url.lastPathComponent)))
                        } catch { result.resume(throwing: error) }
                    }
                }
            } catch {
                guard image || provider.canLoadObject(ofClass: UIImage.self) else { throw error }
                imageFile = true
            }
        }
        if imageFile {
            // 优先请求实际公开编码，而不是注册顺序中任意 conform .data 的表示。
            for type in types {
                do { return try await representation(provider, type: type, in: staging, image: true) }
                catch { try Task.checkCancellation() }
            }
            if provider.canLoadObject(ofClass: UIImage.self) {
                let filename = TSShareImage.name(provider.suggestedName, extension: "png")
                return try await withCheckedThrowingContinuation { result in
                    provider.loadObject(ofClass: UIImage.self) { object, error in
                        do {
                            if let error { throw error }
                            guard let image = object as? UIImage, let data = image.pngData() else {
                                throw TSShareState.failure("无法读取分享图片")
                            }
                            result.resume(returning: try stagePNG(data, name: filename, in: staging))
                        } catch { result.resume(throwing: error) }
                    }
                }
            }
            throw TSShareState.failure("无法读取有效的分享图片")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier) {
            return try await representation(provider, type: UTType.folder.identifier, in: staging, image: false)
        }
        if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) {
            return try await representation(provider, type: type, in: staging, image: false)
        }
        throw TSShareState.failure("请选择文件")
    }

    nonisolated private static func representation(_ provider: NSItemProvider, type: String, in staging: URL, image: Bool) async throws -> URL {
        try await withCheckedThrowingContinuation { result in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    if let error { throw error }
                    guard let url else { throw TSShareState.failure("无法读取分享文件") }
                    result.resume(returning: try copy(url, in: staging, image: image))
                } catch { result.resume(throwing: error) }
            }
        }
    }

    // 在系统回调结束前完成暂存；只有 ImageIO 识别的图像才能使用相应后缀。
    nonisolated private static func copy(_ url: URL, in staging: URL, image: Bool) throws -> URL {
        if image || TSShareImage.isRasterName(url.lastPathComponent) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if try TSShareImage.isArchive(url) {
                // 截屏编辑器可能通过 fileURL 或 public.png 返回安全归档的 UIImage。
                // 只允许 UIKit UIImage 根对象解档，绝不把归档原字节交给文件发送器。
                guard try TSFileTransfer.bts(url) <= 64 * 1024 * 1024,
                      let object = try NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: Data(contentsOf: url)),
                      let png = object.pngData() else { throw TSShareState.failure("无法读取分享图片") }
                return try stagePNG(png, name: TSShareImage.name(url.lastPathComponent, extension: "png"), in: staging)
            }
            let name = try TSShareImage.filename(url)
            return try stageImage(url, name: name, in: staging)
        }
        return try TSFileTransfer.stage(url, in: staging)
    }

    nonisolated private static func stagePNG(_ data: Data, name: String, in staging: URL) throws -> URL {
        let folder = staging.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try data.write(to: file, options: .atomic)
        return try stageImage(file, name: name, in: staging)
    }

    // 校验即将发送的副本，而非只校验提供方临时 URL；拒绝格式与后缀不符的任何文件。
    nonisolated private static func stageImage(_ url: URL, name: String, in staging: URL) throws -> URL {
        let result = try TSFileTransfer.stage(url, in: staging, name: name)
        do {
            guard try TSShareImage.filename(result) == result.lastPathComponent else {
                throw TSShareState.failure("分享图片格式不符")
            }
            TSLogs.trace("share image verified format=\(result.pathExtension) bytes=\(try TSFileTransfer.bts(result)) build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?")", in: nil)
            return result
        } catch {
            try? FileManager.default.removeItem(at: result)
            throw error
        }
    }

    // 实时确认连接、有效期和 Profile，不能仅信任共享文件中的旧元数据
    private func loadAccount() async {
        guard !state.refreshing, !transfer.busy, !closed, !state.files.isEmpty else { return }
        state.refreshing = true
        defer { state.refreshing = false }
        do {
            let snapshot = try TSShareState.load()
            guard snapshot.socket == TSLocalAPI.defaultSocketPath() else { throw TSShareState.failure("请先连接当前账户") }
            let status = try await TSLocalAPI.fetchStatus(socketPath: snapshot.socket)
            guard !closed else { return }
            guard status.backendState == "Running", !status.keyExpired, status.keyExpiry.map({ $0 > Date() }) ?? true else {
                throw TSShareState.failure("请先连接当前账户")
            }
            let current = try TSShareState.load()
            guard current.account.id == snapshot.account.id, current.account.nodeID == snapshot.account.nodeID,
                  current.account.serverUrl == snapshot.account.serverUrl, current.socket == snapshot.socket else {
                throw TSShareState.failure("后台账户已改变")
            }
            state.error = nil
            state.account = snapshot.account
            state.peers = status.peers.filter { $0.taildropAvailable }
            transfer.configure(account: snapshot.account, socketPath: snapshot.socket)
        } catch {
            state.account = nil
            state.peers = []
            TSLogs.trace("share snapshot error=\(error.localizedDescription)", in: nil)
            state.error = "无法获取设备：\(error.localizedDescription)"
        }
    }

    // 取消扩展只清理本次传输副本，不停止主 App 后台服务
    private func close() {
        if transfer.busy { transfer.cancel(); return }
        transfer.dscrd()
        closed = true
        do { if FileManager.default.fileExists(atPath: workspace.path) { try FileManager.default.removeItem(at: workspace) } }
        catch { state.error = error.localizedDescription; return }
        extensionContext?.completeRequest(returningItems: nil)
    }
}

// 分享面板仅保存本次文件和可选设备
final class SharePanelState: ObservableObject {
    var staging: URL?
    var refresh: @MainActor () async -> Void = {}
    @Published var refreshing = false
    @Published var files: [URL] = []
    @Published var account: TSAccountItem?
    @Published var peers: [TSTailscalePeer] = []
    @Published var error: String?
}

struct SharePanel: View {
    @ObservedObject var state: SharePanelState
    @ObservedObject var transfer: TSFileTransfer
    let close: () -> Void

    var body: some View {
        NavigationView {
            List {
                if transfer.busy { TSFileProgressView(transfer: transfer) }
                TSFileRetry(transfer: transfer, peers: state.peers).disabled(state.refreshing)
                Section(header: Text("发送文件")) {
                    if state.files.isEmpty && state.error == nil { ProgressView("正在读取文件") }
                    ForEach(state.files, id: \.self) { file in
                        Label { TSScrollText(text: file.lastPathComponent) } icon: { Image(systemName: file.hasDirectoryPath ? "folder" : "doc") }
                    }
                    if let account = state.account {
                        Label { TSScrollText(text: account.name, font: TSTheme.detailFont) } icon: { Image(systemName: "person.crop.circle") }
                            .foregroundColor(TSTheme.textSecondary)
                    }
                }
                Section(header: Text("选择设备")) {
                    ForEach(state.peers, id: \.nodeID) { peer in
                        Button { transfer.send(state.files, to: peer, staged: state.staging) } label: {
                            TSFilePeerLabel(peer: peer).font(TSTheme.menuFont)
                        }
                        .disabled(!peer.canSend || transfer.busy || state.refreshing || state.files.isEmpty)
                    }
                    if state.refreshing { ProgressView("正在查找设备") }
                    else if state.peers.isEmpty && !state.files.isEmpty && state.error == nil {
                        Text("暂无可发送设备").foregroundColor(TSTheme.textSecondary)
                    }
                }
                if let error = state.error { Label(error, systemImage: "exclamationmark.circle").font(TSTheme.detailFont).foregroundColor(TSTheme.warning) }
                if let message = transfer.message { Text(message).font(TSTheme.detailFont).foregroundColor(TSTheme.textSecondary) }
            }
            .tsList()
            .refreshable { await state.refresh() }
            .navigationTitle("文件传输")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) {
                        Label(transfer.busy ? "取消传输" : "完成", systemImage: transfer.busy ? "xmark.circle" : "xmark").tsIcon()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .tsthm()
    }
}
