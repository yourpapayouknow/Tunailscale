// 使用官方 Taildrop 协议流式发送、CLI 接收，不加载整个文件
import Foundation
import Combine
import CryptoKit

extension TSTailscalePeer {
    // 在线、允许传输且具有有效接收地址时才启用发送。
    var canSend: Bool { online && taildropAvailable && !nodeID.isEmpty && dropURL != nil }

    // 只允许由当前设备提供、指向自身的原生接收地址。
    var dropURL: URL? {
        guard ip != "--", !ip.isEmpty else { return nil }
        return peerAPIURLs.compactMap(URL.init(string:)).first { url in
            url.scheme == "http" && url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == ip
                && (1...65535).contains(url.port ?? 0) && url.user == nil && url.password == nil
                && (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
        }
    }
}

// 以实际发送或落盘的字节数采样，不把打包和等待回包算入速率。
struct TSFileProgress {
    let title: String
    let total: Int64
    private(set) var done: Int64 = 0
    private(set) var speed: Int64?
    private var timestamp: TimeInterval

    // 每个传输阶段单独计时。
    init(_ title: String, total: Int64 = 0, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.title = title
        self.total = max(0, total)
        timestamp = now
    }

    // 限制累计值和速率，忽略倒序或重复回调。
    mutating func smpl(_ bytes: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard total > 0, now > timestamp, bytes >= done else { return }
        let current = min(bytes, total)
        let rate = Double(current - done) / (now - timestamp)
        speed = rate < Double(Int64.max) ? Int64(rate) : .max
        done = current
        timestamp = now
    }
}

@MainActor
final class TSFileTransfer: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var progress = TSFileProgress("正在准备")
    @Published private(set) var files: [URL] = []
    @Published private(set) var incomplete: [URL] = []
    @Published var message: String?
    @Published private(set) var received: URL?
    private(set) var directory: URL?
    private var downloads: URL?
    private var listed: [URL: UInt64] = [:]
    private var job: URL?
    private var pid: pid_t = 0
    private var timer: Timer?
    private var measuring = false
    private var priorSizes: [String: Int64] = [:]
    private var account: TSAccountItem?
    private var socket = ""
    private let executable: String
    private var lease: TSAccountLease?
    private var receiving: URL?
    private var retryFolder: URL?
    private var batch: TSDropBatch?
    private(set) var resolved = false
    private let session: URLSession
    private var upload: URLSessionUploadTask?
    private var packing: Task<Void, Never>?
    private var cancelling = false
    // 重试持有已准备好的唯一副本，工作目录与每次请求的日志目录分开回收。
    private struct Upload {
        let file: URL
        let folder: URL
        let bytes: Int64
        let node: String
        let name: String
        var unconfirmed = false
    }
    private var current: Upload?
    @Published private(set) var retryName: String?
    private var failed: Upload? {
        didSet { retryName = failed.map { "\($0.file.lastPathComponent) → \($0.name)" } }
    }
    var unconfirmed: Bool { failed?.unconfirmed == true }

    // 注入测试二进制；正式运行始终使用包内 CLI
    init(executable: String = Bundle.main.bundleURL.appendingPathComponent("tailscale").path, configuration: URLSessionConfiguration = .ephemeral) {
        self.executable = executable
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: TSNoRedirect(), delegateQueue: nil)
    }

    // 为每个原生账户分配稳定目录，不把邮件地址或密钥用作路径
    static func folder(for account: TSAccountItem, downloads: URL) -> URL {
        let identity = account.serverUrl + "|" + account.id
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return downloads.appendingPathComponent("Taildrop").appendingPathComponent(key)
    }

    // 用账户及节点身份区分重新连接和切换账户。
    private func mtchs(_ active: TSAccountItem?) -> Bool {
        guard let account, let active, active.isActive else { return false }
        return account.id == active.id && account.nodeID == active.nodeID &&
            account.serverUrl == active.serverUrl && account.name == active.name
    }

    // 页面退出后仍需及时清除前一账户的文件、任务与提示。
    func invldt(_ active: TSAccountItem?) {
        guard account != nil, !mtchs(active) else { return }
        if busy { cancel() }
        dscrd()
        self.account = nil
        directory = nil
        downloads = nil
        received = nil
        message = nil
        reload()
    }

    // 重新进入同一账户时沿用正在传输的任务。
    func configure(account: TSAccountItem?, socketPath: String, downloads: URL? = nil, history: URL? = nil) {
        invldt(account)
        guard !busy || cancelling else { return }
        self.account = account
        socket = socketPath
        self.downloads = downloads
        directory = account.flatMap { account in (history ?? downloads).map { Self.folder(for: account, downloads: $0) } }
        reload()
    }

    // 回到前台后只交付一次当前账户的打开请求。
    func tkrcvd(for active: TSAccountItem?) -> URL? {
        guard let received, mtchs(active) else { return nil }
        self.received = nil
        if message == "文件传输完成" { message = nil }
        return received
    }

    // 只列出本账户目录中的普通文件，不跟随文件符号链接
    func reload() {
        files = []
        listed.removeAll()
        incomplete = []
        guard let directory = directory, FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try checkDirectory(directory)
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
            incomplete = try entries.filter { url in
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return url.lastPathComponent.hasPrefix("接收中-") && UUID(uuidString: String(url.lastPathComponent.dropFirst(4))) != nil
                    && values.isDirectory == true && values.isSymbolicLink != true
            }
            let legacy = try entries
                .filter { url in
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    return values.isRegularFile == true && values.isSymbolicLink != true
                }
            for url in legacy {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                listed[url] = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            }
            let current = try rcrds(directory).compactMap { name, number -> URL? in
                guard let url = try rcpt(name, number) else { return nil }
                listed[url] = number
                return url
            }
            files = (legacy + current).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch { message = error.localizedDescription }
    }

    // 预览、导出和删除前复核当前账户、列表快照和磁盘上的同一文件。
    func vrfy(_ url: URL, for active: TSAccountItem?) -> Bool {
        guard !busy, mtchs(active),
              let directory, let number = listed[url], files.contains(url) else { return false }
        do {
            try checkDirectory(directory)
            if url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                return attrs[.type] as? FileAttributeType == .typeRegular &&
                    (attrs[.systemFileNumber] as? NSNumber)?.uint64Value == number
            }
            guard try rcrds(directory)[url.lastPathComponent] == number else { return false }
            return try rcpt(url.lastPathComponent, number)?.standardizedFileURL == url.standardizedFileURL
        } catch { return false }
    }

    // 只读取当前账户的文件名和文件号，不枚举用户下载目录。
    private func rcrds(_ directory: URL) throws -> [String: UInt64] {
        let url = directory.appendingPathComponent(".downloads.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw TSShareState.failure("下载记录无效")
        }
        return try JSONDecoder().decode([String: UInt64].self, from: Data(contentsOf: url))
    }

    // 外部删除、移动、替换或符号链接均不能冒充原收件。
    private func rcpt(_ name: String, _ number: UInt64) throws -> URL? {
        guard let downloads, !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        try checkDirectory(downloads)
        let url = downloads.appendingPathComponent(name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.systemFileNumber] as? NSNumber)?.uint64Value == number else { return nil }
        return url
    }

    // 校验仅由 App 创建的 Taildrop 两层目录，拒绝重定向到其他位置
    private func checkDirectory(_ directory: URL) throws {
        for url in [directory.deletingLastPathComponent(), directory] {
            if FileManager.default.fileExists(atPath: url.path), try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeSymbolicLink {
                throw NSError(domain: "Taildrop", code: Int(ELOOP), userInfo: [NSLocalizedDescriptionKey: "拒绝使用符号链接接收目录"])
            }
        }
    }

    // 只处理用户确认的清单，拒绝时不创建下载目录。
    func rslv(_ selection: TSDropBatch, accept: Bool, retry: URL? = nil) {
        guard !busy, let account = account, let directory = directory else { return }
        resolved = false
        received = nil
        guard selection.mtchs(TSShareState(account: account, socket: socket)) else {
            message = "后台账户已改变"
            return
        }
        do {
            let job = try workspace(accept ? "receive" : "decline")
            batch = selection
            progress = TSFileProgress(accept ? "正在准备" : "正在拒绝")
            busy = true
            let manifest = job.appendingPathComponent("selection.json")
            let data = try JSONEncoder().encode(selection.files)
            try data.write(to: manifest, options: .atomic)
            let args = ["file", "get", "--selection=\(manifest.path)"]
            if let retry {
                let pending = try pnnd(retry)
                guard Set(selection.files).isSubset(of: Set(pending)) else { throw TSShareState.failure("重试清单已改变") }
                retryFolder = retry
            }
            if !accept {
                launch(args + ["/dev/null"])
                return
            }
            guard let downloads else { throw TSShareState.failure("无法定位下载文件夹") }
            try checkDirectory(downloads)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            try checkDirectory(directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.spc(Self.sz(selection.files.map(\.size)), at: directory)
            // 仅在已核实的私有残片目录重领，下载目录始终执行重名保留。
            if let retry {
                receiving = retry
                launch(args + ["--conflict=overwrite", retry.path])
                return
            }
            let staging = directory.appendingPathComponent("接收中-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            receiving = staging
            try data.write(to: Self.mnfst(staging), options: .atomic)
            TSLogs.trace("receive staging=\(staging.path)", in: job)
            launch(args + ["--conflict=rename", staging.path])
        } catch { finish(error.localizedDescription) }
    }

    // 先固定目标身份，再在安全作用域中准备唯一的发送副本。
    func send(_ sources: [URL], to peer: TSTailscalePeer, staged: URL? = nil) {
        guard !sources.isEmpty, !busy, account?.isActive == true else { return }
        guard socket == TSLocalAPI.defaultSocketPath() else { message = "请重新连接"; return }
        guard peer.online else { message = "设备离线"; return }
        guard peer.canSend else {
            message = "设备未提供有效的文件接收地址"
            return
        }
        let node = peer.nodeID, name = peer.displayName
        do {
            let token = try workspace("send")
            dscrd()
            progress = TSFileProgress("正在准备文件")
            busy = true
            packing = Task.detached(priority: .userInitiated) { [weak self] in
                let result = Result {
                    let file = try Self.pck(sources, in: token, staged: staged)
                    return Upload(file: file, folder: token, bytes: try Self.bts(file), node: node, name: name)
                }
                await MainActor.run { [weak self] in
                    guard let self, self.job == token else { try? FileManager.default.removeItem(at: token); return }
                    self.packing = nil
                    guard !self.cancelling else { self.finish(nil); return }
                    switch result {
                    case .success(let prepared): self.snd(prepared, token: token)
                    case .failure(let error): self.finish(error.localizedDescription)
                    }
                }
            }
        } catch { message = error.localizedDescription }
    }

    // 使用原文件和设备重新发起请求，新的任务目录隔离迟到回包。
    func rtry() {
        guard !busy, var failed, account?.isActive == true else { return }
        guard socket == TSLocalAPI.defaultSocketPath() else { message = "请重新连接"; return }
        do {
            let token = try workspace("retry")
            self.failed = nil
            failed.unconfirmed = false
            busy = true
            snd(failed, token: token)
        } catch { message = error.localizedDescription }
    }

    // 重试入口随原接收设备的在线状态同步变化。
    func cnrtry(_ peers: [TSTailscalePeer]) -> Bool {
        guard let failed else { return false }
        return peers.contains { $0.nodeID == failed.node && $0.canSend }
    }

    // 手动放弃重试或切换账户时仅移除本次任务的私有副本。
    func dscrd() {
        guard let failed else { return }
        message = nil
        rmjob(failed.folder)
        self.failed = nil
    }

    // 清理本应用分配的任务目录，分享源由扩展在关闭时释放。
    private func rmjob(_ folder: URL) {
        do { try FileManager.default.removeItem(at: folder) }
        catch { message = "临时文件清理失败: \(error.localizedDescription)" }
    }

    // 每次请求都核对实时账户和原节点，地址变化时使用本次查询结果。
    private func snd(_ prepared: Upload, token: URL) {
        current = prepared
        progress = TSFileProgress("正在核对设备")
        authorize {
            let status = try await TSLocalAPI.fetchStatus(socketPath: self.socket)
            guard self.job == token else { return }
            guard status.backendState == "Running", !status.keyExpired, status.keyExpiry.map({ $0 > Date() }) ?? true else {
                throw TSShareState.failure("请重新连接")
            }
            guard let peer = status.peers.first(where: { $0.nodeID == prepared.node }), peer.taildropAvailable else {
                throw TSShareState.failure("原设备不可用")
            }
            guard peer.online else { throw TSShareState.failure("设备离线") }
            guard let base = peer.dropURL else { throw TSShareState.failure("接收地址无效") }
            guard (try? Self.bts(prepared.file)) == prepared.bytes else {
                self.finish("副本已失效，请重新选择")
                return
            }
            self.put(prepared, base: base, token: token)
        }
    }

    // 从磁盘上传，只有 HTTP 200 才表示对端已接收。
    private func put(_ prepared: Upload, base: URL, token: URL) {
        var request = URLRequest(url: base.appendingPathComponent("v0/put").appendingPathComponent(prepared.file.lastPathComponent))
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(prepared.bytes), forHTTPHeaderField: "Content-Length")
        TSLogs.trace("upload bytes=\(prepared.bytes) target=\(base.host ?? "")", in: job)
        upload = session.uploadTask(with: request, fromFile: prepared.file) { [self] data, response, error in
            Task { @MainActor in
                guard self.job == token else { return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                TSLogs.trace("upload HTTP=\(code) error=\(error?.localizedDescription ?? "<none>")", in: self.job)
                if self.cancelling { self.finish(nil) }
                else if code == 0, let error = error as? URLError,
                        error.code == .timedOut || error.code == .networkConnectionLost { self.ncnfrmd() }
                else if let error { self.finish(error.localizedDescription, keep: true) }
                else if code == 200 { self.finish("文件传输完成") }
                else { self.finish("发送失败 (HTTP \(code))\n\(String(decoding: (data ?? Data()).prefix(2000), as: UTF8.self))", keep: true) }
            }
        }
        progress = TSFileProgress("正在发送", total: prepared.bytes)
        tck()
        upload?.resume()
    }

    // 创建任务专属临时目录，取消只能清理自己的副本与日志
    private func workspace(_ operation: String) throws -> URL {
        let lease = try TSAccountLease.acquire(exclusive: false)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ts-file-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { lease?.release(); throw error }
        self.lease = lease
        job = url
        TSLogs.trace("begin operation=\(operation) build=\(TSLogs.build) socket=\(socket) previous_message=\(message ?? "<none>")", in: job)
        message = nil
        return url
    }

    // 参数直接传给 posix_spawn，不经过 shell
    private func launch(_ arguments: [String]) {
        authorize { try self.spawn(arguments) }
    }

    // 发送和接收共用固定账户验证，取消后忽略迟到回包
    private func authorize(_ action: @escaping () async throws -> Void) {
        guard let job = job, let account = account else { return }
        let snapshot = TSShareState(account: account, socket: socket)
        TSLocalAPI.listProfiles(socketPath: socket) { [weak self] profiles, error in
            Task { @MainActor [weak self] in
                guard let self = self, self.job == job else { return }
                guard error == nil, profiles.contains(where: { snapshot.matches($0) }) else {
                    self.finish(error?.localizedDescription ?? "后台账户已改变，请重新选择账户", keep: error != nil)
                    return
                }
                do {
                    #if os(iOS)
                    if let batch = self.batch {
                        let connected = try await TSDropBatch.cnnctd(snapshot.socket)
                        guard self.job == job else { return }
                        guard connected, batch.mtchs(try TSShareState.load()) else {
                            throw TSShareState.failure("当前隧道已改变")
                        }
                    }
                    #endif
                    try await action()
                }
                catch { if self.job == job { self.finish(error.localizedDescription, keep: true) } }
            }
        }
    }

    // 持共享账户锁验证后，再直接启动 CLI
    private func spawn(_ arguments: [String]) throws {
        guard let job = job else { return }
        if let retryFolder, let batch {
            for file in try prtls(retryFolder, files: batch.files) {
                priorSizes[file.lastPathComponent] = try Self.bts(file)
            }
        }
        var number: Int32 = 0
        var detail: NSString?
        let result = SpawnRoot.spawnHelperBinary(executable, args: ["--socket=\(socket)"] + arguments, environment: [:], root: false, logPath: job.appendingPathComponent("transfer.log").path, pid: &pid, errNum: &number, errMsg: &detail)
        TSLogs.trace("spawn result=\(result) errno=\(number) pid=\(pid)", in: job)
        guard result == 0 else { throw NSError(domain: "Taildrop", code: Int(number), userInfo: [NSLocalizedDescriptionKey: detail as String? ?? "文件传输启动失败"]) }
        if receiving != nil, let batch {
            progress = TSFileProgress("正在保存", total: Self.sz(batch.files.map(\.size)))
        }
        tck()
    }

    // 发送和接收共用当前任务的轮询时钟。
    private func tck() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // 后台统计 CLI 正在写入的本批文件，迟到的读数不能进入下一次任务。
    private func msr() {
        guard !measuring, let job, let receiving, let files = batch?.files, progress.total > 0 else { return }
        measuring = true
        Task.detached(priority: .utility) { [weak self, priorSizes] in
            let bytes = Self.sz(files.map { file in
                let written = (try? Self.bts(receiving.appendingPathComponent(file.name))) ?? 0
                return priorSizes[file.name] == written ? 0 : min(file.size, written)
            })
            await self?.rcrd(bytes, for: job)
        }
    }

    // 仅更新未结束任务的读数。
    private func rcrd(_ bytes: Int64, for job: URL) {
        guard self.job == job else { return }
        measuring = false
        progress.smpl(bytes)
    }

    // 只在主执行器轮询或取消，避免两个 waitpid 争抢同一个子进程
    func poll() {
        if let upload {
            progress.smpl(upload.countOfBytesSent)
            return
        }
        guard pid > 0 else { return }
        let result = SpawnRoot.pollChild(pid)
        guard result != -EAGAIN else { msr(); return }
        pid = 0
        TSLogs.trace("exit code=\(result) operation=\(receiving != nil ? "receive" : "decline")", in: job)
        let detail = job.flatMap { try? String(contentsOf: $0.appendingPathComponent("transfer.log"), encoding: .utf8) }
        if result == 0 {
            do {
                // 完整接收后才发布到列表，拒绝只回报删除结果。
                guard let batch else { throw TSShareState.failure("收件清单已改变") }
                guard let receiving else {
                    try rtrd(batch.files)
                    resolved = true
                    finish("已拒绝")
                    return
                }
                let saved = try publish(receiving, files: batch.files)
                resolved = !saved.isEmpty && saved.count == batch.files.count
                if resolved {
                    self.receiving = nil
                    received = downloads
                }
                finish(resolved ? "文件传输完成" : nil)
            }
            catch { finish("文件已接收，但整理失败: \(error.localizedDescription)") }
        } else { finish("传输未完成，请重试 (\(result))\n\(detail?.suffix(2000) ?? "")") }
    }

    // 恢复清单放在批次目录之外，避免与用户文件名冲突。
    private static func mnfst(_ folder: URL) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).json")
    }

    // 只允许处理本账户列表中的待恢复目录。
    private func chkstg(_ folder: URL) throws {
        guard let directory, incomplete.contains(folder),
              folder.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw TSShareState.failure("收件记录已改变")
        }
        try checkDirectory(directory)
        try checkDirectory(folder)
        guard try FileManager.default.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw TSShareState.failure("收件记录已改变")
        }
    }

    // 无原始清单的旧残留不得自动恢复为完整文件。
    private func pnnd(_ folder: URL) throws -> [TSDropFile] {
        try chkstg(folder)
        let manifest = Self.mnfst(folder)
        guard (try? FileManager.default.attributesOfItem(atPath: manifest.path)[.type] as? FileAttributeType) == .typeRegular else {
            throw TSShareState.failure("缺少恢复清单，请重新接收")
        }
        return try TSDropBatch.lst(Data(contentsOf: manifest))
    }

    // 未完成列表显示首个文件名，兼容无清单的旧目录。
    func ttl(_ folder: URL) -> String {
        guard let items = try? pnnd(folder), let first = items.first else { return folder.lastPathComponent }
        return items.count == 1 ? first.name : "\(first.name)等\(items.count)项"
    }

    // 更新剩余清单，移除已处理的空目录。
    private func rmndr(_ folder: URL, _ items: [TSDropFile]) throws {
        let fm = FileManager.default
        if items.isEmpty, try fm.contentsOfDirectory(atPath: folder.path).isEmpty {
            try fm.removeItem(at: folder)
            try fm.removeItem(at: Self.mnfst(folder))
            if receiving == folder { receiving = nil }
        } else {
            try JSONEncoder().encode(items).write(to: Self.mnfst(folder), options: .atomic)
        }
    }

    // 仅允许重领缺失项和更短的普通文件，不替换完整文件或链接。
    private func prtls(_ folder: URL, files: [TSDropFile]) throws -> [URL] {
        try chkstg(folder)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        var partials: [URL] = []
        for file in files {
            let url = folder.appendingPathComponent(file.name)
            if !names.contains(file.name), !FileManager.default.fileExists(atPath: url.path) { continue }
            guard names.contains(file.name), try Self.bts(url) < file.size else { throw TSShareState.failure("残留文件已改变") }
            partials.append(url)
        }
        return partials
    }

    // 明确拒绝且后台确认后才移除对应的本地残片。
    private func rtrd(_ completed: [TSDropFile]) throws {
        guard let folder = retryFolder, !completed.isEmpty else { return }
        let pending = try pnnd(folder)
        let done = Set(completed)
        for url in try prtls(folder, files: completed) { try FileManager.default.removeItem(at: url) }
        try rmndr(folder, pending.filter { !done.contains($0) })
    }

    // 恢复清单中已写完的文件，返回仍需重新领取的项目。
    func rstr(_ folder: URL) throws -> [TSDropFile] {
        guard !busy else { throw TSShareState.failure("正在传输") }
        let lock = try TSDropBatch.lck()
        defer { lock?.release(); reload() }
        let pending = try pnnd(folder)
        let saved = Set(try publish(folder, files: pending))
        let missing = pending.filter { !saved.contains($0) }
        if missing.isEmpty && !saved.isEmpty { received = downloads }
        return missing
    }

    // 用户确认后仅清理指定批次，不触碰下载目录和后台收件箱。
    func clnr(_ folder: URL) {
        guard !busy else { return }
        do {
            let lock = try TSDropBatch.lck()
            defer { lock?.release(); reload() }
            try chkstg(folder)
            try FileManager.default.removeItem(at: folder)
            let manifest = Self.mnfst(folder)
            if FileManager.default.fileExists(atPath: manifest.path) { try FileManager.default.removeItem(at: manifest) }
        } catch { message = error.localizedDescription }
    }

    // 只发布清单内名称、类型和字节数都相符的文件，遇到重名保留两份。
    private func publish(_ folder: URL, files: [TSDropFile]) throws -> [TSDropFile] {
        guard let directory, let downloads else { throw TSShareState.failure("无法定位下载文件夹") }
        try checkDirectory(directory)
        try checkDirectory(folder)
        try checkDirectory(downloads)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let lock = try TSAccountLease(file: directory.appendingPathComponent(".downloads.lock"), exclusive: true)
        defer { lock.release() }
        var records = try rcrds(directory)
        var completed: [TSDropFile] = []
        let pending = retryFolder == folder ? try pnnd(folder) : files
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        do {
            for item in files where names.contains(item.name) {
                let file = folder.appendingPathComponent(item.name)
                guard try Self.bts(file) == item.size else { continue }
                let saved = try Self.plc(file, in: downloads, move: true)
                do {
                    let attrs = try FileManager.default.attributesOfItem(atPath: saved.path)
                    guard let number = attrs[.systemFileNumber] as? NSNumber else { throw TSShareState.failure("无法确认下载文件") }
                    records[saved.lastPathComponent] = number.uint64Value
                    try JSONEncoder().encode(records).write(to: directory.appendingPathComponent(".downloads.json"), options: .atomic)
                } catch {
                    try FileManager.default.moveItem(at: saved, to: file)
                    throw error
                }
                completed.append(item)
            }
        } catch {
            // 后续文件失败时也从待重试清单剔除已登记的项目。
            if !completed.isEmpty {
                let done = Set(completed)
                try rmndr(folder, pending.filter { !done.contains($0) })
            }
            throw error
        }
        let done = Set(completed)
        try rmndr(folder, pending.filter { !done.contains($0) })
        TSLogs.trace("published files=\(done.count)", in: job)
        return completed
    }

    // 请求已发出但未取得回执，保留副本供核对后手动重发。
    private func ncnfrmd() {
        current?.unconfirmed = true
        finish("未确认送达，请先核对收件端", keep: true)
    }

    // 后台时间耗尽时区分正在上传、尚未发送和接收任务。
    func expr() {
        guard busy else { return }
        let detail = "后台时间已用完，请重试"
        if let upload, !cancelling {
            upload.cancel()
            ncnfrmd()
        } else if current != nil, !cancelling {
            finish(detail, keep: true)
        } else {
            cancel()
            if message == nil { message = detail }
        }
    }

    // 取消仅终止当前传输子进程，不删除用户的源文件或已接收文件
    func cancel() {
        guard busy else { return }
        if let packing { cancelling = true; packing.cancel(); return }
        if let upload = upload { cancelling = true; upload.cancel(); return }
        if pid > 0 {
            let result = SpawnRoot.terminateChild(pid)
            guard result == 0 else { message = "取消传输失败 (\(result))"; return }
            pid = 0
        }
        finish(nil)
    }

    // 回收本次临时目录并刷新真实文件列表
    private func finish(_ detail: String?, keep: Bool = false) {
        packing = nil
        upload = nil
        cancelling = false
        timer?.invalidate()
        timer = nil
        measuring = false
        priorSizes.removeAll()
        TSLogs.trace("finish message=\(detail ?? "<none>") previous_message=\(message ?? "<none>")", in: job)
        if let job = job {
            do { try TSLogs.retainTransfer(from: job) }
            catch { NSLog("Unable to retain file transfer diagnostics: %@", error.localizedDescription) }
            if let current {
                if keep { failed = current }
                else if current.folder != job { rmjob(current.folder) }
                self.current = nil
            }
            if failed?.folder != job { rmjob(job) }
        }
        job = nil
        if let detail = detail { message = detail }
        if let receiving = receiving {
            if receiving != retryFolder, (try? FileManager.default.contentsOfDirectory(atPath: receiving.path).isEmpty) == true {
                try? FileManager.default.removeItem(at: receiving)
                try? FileManager.default.removeItem(at: Self.mnfst(receiving))
            } else {
                message = (message.map { $0 + "\n" } ?? "") + "未验证完整的文件已保留，可在“未完成”中恢复。"
            }
            self.receiving = nil
        }
        reload()
        batch = nil
        retryFolder = nil
        lease?.release()
        lease = nil
        busy = false
    }

    // 删除前验证仍是本账户目录中的普通文件
    func delete(_ url: URL) {
        guard !busy, let directory = directory else { return }
        do {
            try checkDirectory(directory)
            guard listed[url] != nil else { return }
            let lock = try TSAccountLease(file: directory.appendingPathComponent(".downloads.lock"), exclusive: true)
            defer { lock.release() }
            guard vrfy(url, for: account) else { reload(); throw TSShareState.failure("文件已变更，请重新选择") }
            if url.deletingLastPathComponent().standardizedFileURL.path != directory.standardizedFileURL.path {
                var records = try rcrds(directory)
                try FileManager.default.removeItem(at: url)
                records[url.lastPathComponent] = nil
                try JSONEncoder().encode(records).write(to: directory.appendingPathComponent(".downloads.json"), options: .atomic)
            } else {
                try FileManager.default.removeItem(at: url)
            }
            message = "文件已删除，无法恢复"
            reload()
        } catch { message = error.localizedDescription }
    }

    deinit {
        timer?.invalidate()
        session.invalidateAndCancel()
        if let failed { try? FileManager.default.removeItem(at: failed.folder) }
    }
}

// 不允许接收设备将文件上传重定向到其他地址
private final class TSNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
