// 使用真实文件系统验证传输、账户固定和接收中断保护
import Foundation

final class TSTailscalePeer {
    var nodeID = "target-1"
    var displayName = "测试电脑"
    var online = true
    var ip = "100.64.0.2"
    var taildropAvailable = true
    var peerAPIURLs = ["http://[fd7a:115c:a1e0::2]:1234"]
}

// 受控 LocalAPI 回包，不替代任务取消、真实文件准备和账户验证。
final class TransferProtocol: TSFilePutOperation {
    static var received: URLRequest?
    static var status = 200
    static var hold = false
    static var failure: URLError.Code?
    let request: URLRequest
    let result: (TSFilePutResult) -> Void
    private var ended = false
    static let factory: TSFilePutFactory = { socket, peer, file, bytes, _, completion in
        assert(socket == "/tmp/pinned-file.sock")
        var req = URLRequest(url: URL(string: "http://local-tailscaled.sock" + TSLocalFilePut.path(peer: peer, name: file.lastPathComponent)!)!)
        req.httpMethod = "PUT"
        req.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
        return TransferProtocol(request: req, result: completion)
    }
    init(request: URLRequest, result: @escaping (TSFilePutResult) -> Void) {
        self.request = request; self.result = result
    }
    func start() {
        Self.received = request
        guard !Self.hold else { return }
        if Self.failure != nil { finish(.unconfirmed) }
        else { finish(.response(Self.status, Data("{}".utf8))) }
    }
    func cancel() { finish(.cancelled) }
    private func finish(_ value: TSFilePutResult) { guard !ended else { return }; ended = true; result(value) }
}
final class TSTailscaleProfile {
    var profileId = "one"
    var name = "test"
    var serverUrl = "https://controlplane.tailscale.com"
    var nodeID = "node-one"
    var isCurrent = true
}
final class TSLocalAPI {
    static var profiles = [TSTailscaleProfile()]
    static var peers: [TSTailscalePeer] = []
    static var inboxData = Data("null".utf8)
    static var state = "Running"
    static func defaultSocketPath() -> String { "/tmp/pinned-file.sock" }
    // 模拟长轮询返回的原始数据和后续账户核对。
    static func inbox(socketPath: String, wait: Bool, completion: @escaping (Data?, Error?) -> Void) {
        assert(socketPath == defaultSocketPath())
        completion(inboxData, nil)
    }
    static func fetchStatus(socketPath: String) async throws -> (backendState: String, keyExpired: Bool, keyExpiry: Date?, peers: [TSTailscalePeer]) {
        (state, false, nil, peers)
    }
    static func listProfiles(socketPath: String) async throws -> [TSTailscaleProfile] { profiles }
    static var pending: (([TSTailscaleProfile], Error?) -> Void)?
    static var delayed = false
    // 只替代 HTTP，不替代文件路径和账户验证逻辑
    static func listProfiles(socketPath: String, completion: @escaping ([TSTailscaleProfile], Error?) -> Void) {
        assert(socketPath == "/tmp/pinned-file.sock")
        if delayed { pending = completion } else { completion(profiles, nil) }
    }
}
final class SpawnRoot {
    static var arguments: [String] = []
    static var result: Int32 = -EAGAIN
    static var failure: Int32 = 0
    static var stopped = 0
    static var onSpawn: (([String]) -> Void)?
    // 保留真实参数，受控退出码不启动网络或特权进程
    static func spawnHelperBinary(_ path: String, args: [String], environment: [String: String], root: Bool, logPath: String, pid: inout pid_t, errNum: inout Int32, errMsg: inout NSString?) -> Int32 {
        assert(!root && environment.isEmpty && args.first == "--socket=/tmp/pinned-file.sock")
        arguments = args
        if failure != 0 { errNum = failure; return failure }
        pid = 42
        onSpawn?(args)
        return 0
    }
    static func pollChild(_ pid: pid_t) -> Int32 { result }
    static func terminateChild(_ pid: pid_t) -> Int32 { stopped += 1; return 0 }
}

@main
struct TransferTests {
    // 交付主执行器上的异步 Profile 回包
    @MainActor static func settle() async { for _ in 0..<20 { await Task.yield() } }

    // 覆盖正常、空文件、重名、中断、迟到回包和不同账户
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("test-transfer-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let account = TSAccountItem(name: "test", isActive: true, profileId: "one", nodeID: "node-one")
        let transfer = TSFileTransfer(executable: "/test/tailscale", putFactory: TransferProtocol.factory)
        transfer.configure(account: account, socketPath: "/tmp/pinned-file.sock", downloads: root)
        let directory = transfer.directory!
        assert(directory.lastPathComponent.count == 64)
        let other = TSAccountItem(name: "test", profileId: "two")
        assert(TSFileTransfer.folder(for: other, downloads: root) != directory)
        var anotherServer = account
        anotherServer.serverUrl = "https://headscale.example"
        assert(TSFileTransfer.folder(for: anotherServer, downloads: root) != directory)

        // 手动、后台检查空收件箱都不得启动 CLI。
        let state = TSShareState(account: account, socket: TSLocalAPI.defaultSocketPath())
        for raw in ["null", "[]"] {
            TSLocalAPI.inboxData = Data(raw.utf8)
            let empty = try await TSDropBatch.rqst(state, wait: raw == "null")
            assert(empty == nil && transfer.message == nil && SpawnRoot.arguments.isEmpty)
        }
        for raw in ["{}", "[{}]", #"[{"Name":"","Size":0}]"#, #"[{"Name":"../photo","Size":1}]"#,
                    #"[{"Name":"photo","Size":-1}]"#, #"[{"Name":"x","Size":1},{"Name":"x","Size":1}]"#] {
            do { _ = try TSDropBatch(Data(raw.utf8), from: state); assertionFailure("Invalid inbox") }
            catch {}
        }
        let contents = Data(#"[{"Name":"中文.txt","Size":8},{"Name":"empty","Size":0}]"#.utf8)
        let batch = try TSDropBatch(contents, from: state)!
        let subset = try TSDropBatch(contents, from: state, matching: [batch.files[1], TSDropFile(name: "中文.txt", size: 7)])
        assert(subset?.files == [batch.files[1]])
        assert(batch.files.count == 2 && batch.files.last?.size == 0)
        assert(!batch.mtchs(TSShareState(account: anotherServer, socket: state.socket)))
        assert(!batch.mtchs(TSShareState(account: account, socket: "/tmp/auth.sock")))
        TSLocalAPI.inboxData = contents
        TSLocalAPI.state = "Stopped"
        let stopped = try await TSDropBatch.rqst(state, wait: true)
        assert(stopped == nil && SpawnRoot.arguments.isEmpty)
        TSLocalAPI.state = "Running"

        // 拒绝不创建下载目录，固定已展示的清单，忽略重复点击。
        var launches = 0
        SpawnRoot.onSpawn = { args in
            launches += 1
            let path = String(args.first { $0.hasPrefix("--selection=") }!.dropFirst("--selection=".count))
            let manifest = try! Data(contentsOf: URL(fileURLWithPath: path))
            let items = try! JSONDecoder().decode([TSDropFile].self, from: manifest)
            assert(items == batch.files && args.last == "/dev/null")
        }
        transfer.rslv(batch, accept: false)
        transfer.rslv(batch, accept: true)
        await settle()
        assert(launches == 1 && !fm.fileExists(atPath: directory.path))
        SpawnRoot.result = 0
        transfer.poll()
        assert(!transfer.busy && transfer.message == "已拒绝")
        assert(transfer.received == nil)
        SpawnRoot.result = -EAGAIN

        SpawnRoot.onSpawn = { args in
            let destination = URL(fileURLWithPath: args.last!, isDirectory: true)
            try! Data("complete".utf8).write(to: destination.appendingPathComponent("中文.txt"))
            try! Data().write(to: destination.appendingPathComponent("empty"))
        }
        transfer.rslv(batch, accept: true)
        await settle()
        assert(transfer.busy && transfer.files.isEmpty)
        assert(SpawnRoot.arguments.contains("--conflict=rename"))
        SpawnRoot.result = 0
        transfer.poll()
        assert(!transfer.busy && transfer.files.count == 2 && transfer.incomplete.isEmpty)
        assert(transfer.message == "文件传输完成")
        assert(try! Data(contentsOf: root.appendingPathComponent("中文.txt")) == Data("complete".utf8))

        // 只登记本账户下载项，目录中的其他文件和其他账户不可见。
        assert(transfer.received == root)
        assert(transfer.tkrcvd(for: anotherServer) == nil)
        assert(transfer.tkrcvd(for: account) == root && transfer.tkrcvd(for: account) == nil)
        let otherTransfer = TSFileTransfer()
        otherTransfer.configure(account: other, socketPath: state.socket, downloads: root)
        assert(otherTransfer.files.isEmpty)
        otherTransfer.delete(root.appendingPathComponent("中文.txt"))
        transfer.reload()
        assert(transfer.files.count == 2 && transfer.files.allSatisfy { $0.deletingLastPathComponent().path == root.path })

        // 账户切换后即使明确拒收也不能删除原收件箱。
        let stale = try TSDropBatch(contents, from: TSShareState(account: other, socket: state.socket))!
        let previousArgs = SpawnRoot.arguments
        transfer.rslv(stale, accept: false)
        assert(!transfer.busy && SpawnRoot.arguments == previousArgs && transfer.message == "后台账户已改变")

        // 接收同名文件时不覆盖既有内容
        transfer.rslv(batch, accept: true); await settle(); transfer.poll()
        assert(transfer.files.count == 4)
        assert(fm.fileExists(atPath: root.appendingPathComponent("中文 (1).txt").path))
        assert(fm.fileExists(atPath: root.appendingPathComponent("empty (1)").path))

        // CLI 失败可能已从收件箱取走部分文件，全部保留但不当成成功
        SpawnRoot.result = 1
        transfer.rslv(batch, accept: true); await settle(); transfer.poll()
        assert(transfer.files.count == 4 && transfer.incomplete.count == 1)
        let incomplete = transfer.incomplete[0]
        assert(try! Data(contentsOf: incomplete.appendingPathComponent("中文.txt")) == Data("complete".utf8))
        assert(transfer.message?.contains("未验证完整") == true)
        SpawnRoot.result = -EAGAIN
        transfer.rslv(batch, accept: true); await settle(); transfer.cancel()
        assert(!transfer.busy && transfer.files.count == 4 && transfer.incomplete.count == 2)

        // 重建文件页后只恢复清单内长度相符的文件，残片仍可重试或清理。
        let recovery = TSFileTransfer()
        recovery.configure(account: account, socketPath: state.socket, downloads: root)
        let partial = incomplete.appendingPathComponent("中文.txt")
        try Data("cut".utf8).write(to: partial)
        let missing = try recovery.rstr(incomplete)
        assert(missing == [batch.files[0]] && recovery.files.count == 5)
        assert(fm.fileExists(atPath: partial.path))
        assert((try! recovery.rstr(incomplete)) == missing && recovery.files.count == 5)
        otherTransfer.clnr(incomplete)
        assert(fm.fileExists(atPath: partial.path))
        recovery.clnr(incomplete)
        assert(!fm.fileExists(atPath: incomplete.path) && recovery.incomplete.count == 1)
        recovery.delete(root.appendingPathComponent("empty (2)"))

        // 进度以实际累计读数换算速率，允许空文件并忽略迟到的读数。
        var progress = TSFileProgress("正在发送", total: 100, now: 1)
        progress.smpl(30, now: 1.5)
        assert(progress.done == 30 && progress.speed == 60)
        progress.smpl(10, now: 2)
        progress.smpl(200, now: 2.5)
        assert(progress.done == 100 && progress.speed == 70)
        var emptyProgress = TSFileProgress("正在保存", now: 1)
        emptyProgress.smpl(5, now: 2)
        assert(emptyProgress.done == 0 && emptyProgress.speed == nil)
        // 发送只用独立副本，文件名不能覆盖自己的任务日志
        SpawnRoot.onSpawn = nil
        // 已接收列表非空时，空收件箱仍须静默刷新。
        SpawnRoot.result = 0
        transfer.rslv(batch, accept: true); await settle(); transfer.poll()
        assert(!transfer.busy && transfer.files.count == 4 && transfer.incomplete.count == 1)
        assert(transfer.message == nil, "Existing files caused a false transfer notification")
        SpawnRoot.result = -EAGAIN
        let source = root.appendingPathComponent("transfer.log")
        try Data("original".utf8).write(to: source)
        let peer = TSTailscalePeer(); peer.ip = "fd7a:115c:a1e0::2"
        TSLocalAPI.peers = [peer]
        let beforeSend = SpawnRoot.arguments
        TransferProtocol.hold = true
        transfer.send([source], to: peer)
        for _ in 0..<200 {
            if TransferProtocol.received != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(SpawnRoot.arguments == beforeSend, "Native send launched a CLI process")
        assert(TransferProtocol.received?.httpMethod == "PUT")
        assert(TransferProtocol.received?.url?.absoluteString == "http://local-tailscaled.sock/localapi/v0/file-put/target-1/transfer.log")
        assert(TransferProtocol.received?.value(forHTTPHeaderField: "Content-Length") == "8")
        // 文件页重新进入不能取消正在发送的任务。
        transfer.configure(account: account, socketPath: state.socket, downloads: root)
        assert(transfer.busy && transfer.progress.total == 8)
        transfer.cancel()
        for _ in 0..<200 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(try! Data(contentsOf: source) == Data("original".utf8))
        assert(!transfer.busy && transfer.retryName == nil && !transfer.unconfirmed && transfer.message == nil)

        // 发送成功仍显示完成，不受空接收判定影响。
        TransferProtocol.hold = false
        transfer.send([source], to: peer)
        for _ in 0..<200 {
            await settle(); transfer.poll()
            if !transfer.busy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(!transfer.busy && transfer.message == "文件传输完成")
        // 多选只上传一份 ZIP，保留同名、中文和零字节文件。
        let pack = root.appendingPathComponent("zip-test")
        let sibling = root.appendingPathComponent("second")
        try fm.createDirectory(at: sibling, withIntermediateDirectories: false)
        let same = sibling.appendingPathComponent(source.lastPathComponent)
        try Data().write(to: same)
        let sources = [source, same, root.appendingPathComponent("中文.txt")]
        // 分享扩展复用已暂存的输入，单件不再创建第二份副本。
        let staged = root.appendingPathComponent("share-staged")
        let stagedFile = try TSFileTransfer.stage(source, in: staged)
        assert(try! TSFileTransfer.pck([stagedFile], in: root, staged: staged) == stagedFile)
        do { _ = try TSFileTransfer.pck([source], in: root, staged: staged); assertionFailure("Unstaged input") }
        catch {}
        do { try TSFileTransfer.spc(.max, at: root); assertionFailure("No space") }
        catch {}
        assert(TSFileTransfer.sz([.max, 1]) == .max)
        let zip = try TSFileTransfer.pck(sources, in: pack)
        let archive = try Data(contentsOf: zip)
        assert(zip.pathExtension == "zip" && archive.prefix(4) == Data([0x50, 0x4b, 3, 4]))
        for name in ["transfer.log", "transfer (1).log", "中文.txt"] {
            assert(archive.range(of: Data(name.utf8)) != nil)
        }
        // 两处 UTF-8 标记必须一致，避免系统写入的中文名被当作 CP437。
        let utfName = Data("Taildrop/中文.txt".utf8)
        let localName = archive.range(of: utfName)!.lowerBound
        let indexName = archive.range(of: utfName, options: .backwards)!.lowerBound
        assert(localName < indexName)
        assert(archive[localName - 30 + 7] & 8 != 0, "Missing local ZIP UTF-8 flag")
        assert(archive[indexName - 46 + 9] & 8 != 0, "Missing directory ZIP UTF-8 flag")
        let integrity = Process()
        integrity.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        integrity.arguments = ["-tqq", zip.path]
        try integrity.run()
        integrity.waitUntilExit()
        assert(integrity.terminationStatus == 0)
        // 单文件夹自动压缩，保留子目录和空文件，不复制整棵目录。
        let folder = root.appendingPathComponent("资料", isDirectory: true)
        let child = folder.appendingPathComponent("子目录", isDirectory: true)
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try Data().write(to: child.appendingPathComponent("空文件.txt"))
        let zipped = try TSFileTransfer.pck([folder], in: pack)
        assert(zipped.lastPathComponent == "资料.zip")
        assert(try! Data(contentsOf: zipped).range(of: Data("子目录/空文件.txt".utf8)) != nil)
        assert(!fm.fileExists(atPath: pack.appendingPathComponent("Taildrop").path))
        let nestedLink = child.appendingPathComponent("link")
        try fm.createSymbolicLink(at: nestedLink, withDestinationURL: source)
        do { _ = try TSFileTransfer.pck([folder], in: root); assertionFailure("Nested symlink") }
        catch {}
        try fm.removeItem(at: nestedLink)
        do { _ = try TSFileTransfer.pck([folder], in: child); assertionFailure("Recursive archive") }
        catch {}
        transfer.send(sources, to: peer)
        for _ in 0..<400 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(transfer.message == "文件传输完成" && TransferProtocol.received?.url?.pathExtension == "zip")
        assert(try! Data(contentsOf: source) == Data("original".utf8))
        // 非成功状态必须报告失败；错误地址不能向其他主机发送
        TransferProtocol.status = 403
        transfer.send([source], to: peer)
        for _ in 0..<200 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(transfer.message?.contains("HTTP 403") == true && !transfer.unconfirmed)
        // 同一 IP 被别的设备占用时不能重试，原设备恢复后使用相同副本。
        assert(transfer.retryName?.contains(source.lastPathComponent) == true)
        assert(transfer.cnrtry([peer]))
        TransferProtocol.received = nil
        // 同一账户的认证连接不能发送，恢复隧道后仍可继续重试。
        transfer.configure(account: account, socketPath: "/tmp/auth.sock", downloads: root)
        transfer.rtry()
        assert(!transfer.busy && transfer.retryName != nil && TransferProtocol.received == nil)
        transfer.configure(account: account, socketPath: state.socket, downloads: root)
        peer.nodeID = "other-node"
        transfer.rtry()
        for _ in 0..<200 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(TransferProtocol.received == nil && transfer.retryName != nil)
        peer.nodeID = "target-1"
        peer.online = false
        assert(!peer.canSend && !transfer.cnrtry([peer]))
        transfer.rtry()
        for _ in 0..<200 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(TransferProtocol.received == nil && transfer.message == "设备离线")
        peer.online = true
        peer.peerAPIURLs = ["http://[fd7a:115c:a1e0::2]:7777"]
        TransferProtocol.status = 200
        try Data("modified after failure".utf8).write(to: source)
        transfer.rtry()
        for _ in 0..<200 { if !transfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(TransferProtocol.received?.url?.path == "/localapi/v0/file-put/target-1/transfer.log" && transfer.retryName == nil)
        assert(TransferProtocol.received?.value(forHTTPHeaderField: "Content-Length") == "8")
        try Data("original".utf8).write(to: source)
        let previousUpload = TransferProtocol.received?.url
        peer.peerAPIURLs = ["http://evil.example:1234"]
        transfer.send([source], to: peer)
        assert(!transfer.busy && transfer.message?.contains("接收地址") == true)
        assert(TransferProtocol.received?.url == previousUpload)
        peer.peerAPIURLs = ["http://[fd7a:115c:a1e0::2]:1234"]
        TransferProtocol.status = 200
        let shareTransfer = TSFileTransfer(executable: "/forbidden", putFactory: TransferProtocol.factory)
        shareTransfer.configure(account: account, socketPath: "/tmp/pinned-file.sock")
        assert(shareTransfer.directory == nil && shareTransfer.files.isEmpty && shareTransfer.message == nil)
        shareTransfer.send([source], to: peer)
        for _ in 0..<200 { if !shareTransfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(shareTransfer.message == "文件传输完成")
        // 上传已发出却未收到回执，后台到期时先核对收件端，不提示直接重发。
        TransferProtocol.received = nil
        TransferProtocol.hold = true
        shareTransfer.send([stagedFile], to: peer, staged: staged)
        for _ in 0..<200 { if TransferProtocol.received != nil { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(TransferProtocol.received?.httpMethod == "PUT")
        shareTransfer.expr()
        await settle()
        assert(shareTransfer.message == "未确认送达，请先核对收件端", "Unacknowledged upload suggested a blind retry")
        assert(!shareTransfer.busy && shareTransfer.retryName != nil && shareTransfer.unconfirmed)
        // 关闭提示后保留核对状态，选择无需重发只释放当前任务。
        shareTransfer.message = nil
        assert(shareTransfer.unconfirmed && shareTransfer.cnrtry([peer]))
        shareTransfer.dscrd()
        assert(!shareTransfer.unconfirmed && shareTransfer.retryName == nil && fm.fileExists(atPath: stagedFile.path))
        TransferProtocol.hold = false

        // 超时与连接中断都需要核对，明确重发并收到成功回执后清除状态。
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            TransferProtocol.failure = code
            shareTransfer.send([stagedFile], to: peer, staged: staged)
            for _ in 0..<200 { if !shareTransfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
            assert(shareTransfer.unconfirmed && shareTransfer.message == "未确认送达，请先核对收件端")
            TransferProtocol.failure = nil
            shareTransfer.rtry()
            for _ in 0..<200 { if !shareTransfer.busy { break }; try await Task.sleep(nanoseconds: 10_000_000) }
            assert(!shareTransfer.unconfirmed && shareTransfer.retryName == nil && shareTransfer.message == "文件传输完成")
        }

        // 设备核对阶段尚未发出请求，保留普通重试，迟到的授权不能触发上传。
        TSLocalAPI.delayed = true
        TSLocalAPI.pending = nil
        TransferProtocol.received = nil
        shareTransfer.send([stagedFile], to: peer, staged: staged)
        for _ in 0..<200 { if TSLocalAPI.pending != nil { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        assert(TSLocalAPI.pending != nil)
        shareTransfer.expr()
        TSLocalAPI.pending?(TSLocalAPI.profiles, nil)
        await settle()
        TSLocalAPI.delayed = false
        assert(TransferProtocol.received == nil && !shareTransfer.unconfirmed && shareTransfer.retryName != nil)
        assert(shareTransfer.message == "后台时间已用完，请重试")
        // 切换账户必须释放重试记录。
        shareTransfer.configure(account: anotherServer, socketPath: state.socket)
        shareTransfer.rtry()
        assert(!shareTransfer.busy && shareTransfer.retryName == nil && shareTransfer.message == nil)
        assert(fm.fileExists(atPath: stagedFile.path))
        SpawnRoot.result = -EAGAIN

        // 迟到 Profile 回包不能启动已取消任务
        TSLocalAPI.delayed = true
        let previous = SpawnRoot.arguments
        transfer.rslv(batch, accept: false); transfer.cancel()
        TSLocalAPI.pending?(TSLocalAPI.profiles, nil)
        await settle()
        assert(SpawnRoot.arguments == previous && !transfer.busy)
        TSLocalAPI.delayed = false

        // 即使同名账户也必须核对原生 ProfileID 和 NodeID
        TSLocalAPI.profiles[0].nodeID = "other-node"
        transfer.rslv(batch, accept: false); await settle()
        assert(!transfer.busy && SpawnRoot.arguments == previous)
        assert(transfer.message?.contains("后台账户已改变") == true)
        TSLocalAPI.profiles[0].nodeID = "node-one"
        SpawnRoot.failure = ENOENT
        transfer.rslv(batch, accept: true); await settle()
        assert(!transfer.busy && transfer.files.count == 4)
        SpawnRoot.failure = 0

        // 拒绝源符号链接和账户目录重定向，删除不越界
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        do { _ = try TSFileTransfer.stage(link, in: root.appendingPathComponent("copy")); assertionFailure("Accepted symlink") }
        catch {}
        transfer.delete(source)
        assert(fm.fileExists(atPath: source.path))
        transfer.delete(root.appendingPathComponent("empty"))
        assert(transfer.files.count == 3)
        // 用户在“文件”里替换同名内容后，旧记录不再显示或删除新文件。
        let replaced = root.appendingPathComponent("中文.txt")
        assert(transfer.vrfy(replaced, for: account))
        assert(!transfer.vrfy(replaced, for: other))
        try Data("different".utf8).write(to: replaced, options: .atomic)
        assert(!transfer.vrfy(replaced, for: account))
        transfer.reload()
        assert(transfer.files.count == 2 && !transfer.files.contains(replaced))
        transfer.delete(replaced)
        assert(try! Data(contentsOf: replaced) == Data("different".utf8))
        try fm.removeItem(at: directory)
        try fm.createSymbolicLink(at: directory, withDestinationURL: root)
        transfer.rslv(batch, accept: true)
        assert(!transfer.busy && transfer.message?.contains("符号链接") == true)

        // 零字节文件属于真实收件，必须保留并提示完成。
        let zeroTransfer = TSFileTransfer(executable: "/test/tailscale")
        zeroTransfer.configure(account: account, socketPath: "/tmp/pinned-file.sock", downloads: root.appendingPathComponent("zero"))
        SpawnRoot.onSpawn = { args in
            try! Data().write(to: URL(fileURLWithPath: args.last!).appendingPathComponent("empty"))
        }
        SpawnRoot.result = 0
        let zero = try TSDropBatch(Data(#"[{"Name":"empty","Size":0}]"#.utf8), from: state)!
        zeroTransfer.rslv(zero, accept: true); await settle(); zeroTransfer.poll()
        assert(!zeroTransfer.busy && zeroTransfer.files.count == 1)
        assert(zeroTransfer.message == "文件传输完成")
        assert(try! Data(contentsOf: zeroTransfer.files[0]).isEmpty)

        // 反复中断复用私有批次，只重领原清单上的缺项并保留之前的下载。
        SpawnRoot.result = 1
        SpawnRoot.onSpawn = { args in
            let url = URL(fileURLWithPath: args.last!).appendingPathComponent("中文.txt")
            try! Data("cu".utf8).write(to: url)
        }
        zeroTransfer.rslv(batch, accept: true); await settle(); zeroTransfer.poll()
        let interrupted = zeroTransfer.incomplete[0]
        let onlyText = try TSDropBatch(contents, from: state, matching: [batch.files[0]])!
        zeroTransfer.rslv(onlyText, accept: true, retry: interrupted); await settle(); zeroTransfer.poll()
        assert(SpawnRoot.arguments.contains("--conflict=overwrite") && SpawnRoot.arguments.last == interrupted.path)
        assert(zeroTransfer.incomplete == [interrupted])
        SpawnRoot.result = 0
        SpawnRoot.onSpawn = { args in
            try! Data("complete".utf8).write(to: URL(fileURLWithPath: args.last!).appendingPathComponent("中文.txt"))
        }
        zeroTransfer.rslv(onlyText, accept: true, retry: interrupted); await settle(); zeroTransfer.poll()
        assert(zeroTransfer.files.count == 2 && zeroTransfer.incomplete == [interrupted])
        assert(try! zeroTransfer.rstr(interrupted) == zero.files)
        zeroTransfer.clnr(interrupted)
        assert(zeroTransfer.incomplete.isEmpty && zeroTransfer.files.count == 2)

        // 真实原生文件锁允许并行传输，但不允许同时切换账户
        let lock = root.appendingPathComponent("account.lock")
        let shared = try TSAccountLease(file: lock, exclusive: false)
        let second = try TSAccountLease(file: lock, exclusive: false)
        do { _ = try TSAccountLease(file: lock, exclusive: true); assertionFailure("Changed account during transfer") }
        catch {}
        shared.release(); second.release()
        let exclusive = try TSAccountLease(file: lock, exclusive: true)
        do { _ = try TSAccountLease(file: lock, exclusive: false); assertionFailure("Transferred during authentication") }
        catch {}
        exclusive.release()
        print("PASS: Taildrop empty inbox, send/receive notifications, pinned accounts, IPv6, single file and multi-file ZIP integrity, zero-byte, Unicode, duplicate names, Downloads ownership and replacements, interrupted retention, cancellation, stale callbacks, symlink rejection, native account locks")
    }
}
