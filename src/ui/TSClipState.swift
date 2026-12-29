// 跨进程只持久化设备选择，正文始终留在内存。
extension TSAccountItem {
    // 本机节点、账户与控制服务器共同隔离开关和历史。
    var clipScope: String { [serverUrl, id, nodeID ?? ""].joined(separator: "\u{1F}") }
}

// 共享容器套接字只接受本机查询、恢复与清空操作。
struct TSClipRequest: Codable {
    let scope: String
    var version: UUID?
    var clear = false
    var restore: UUID?
}

// 可见页面只在内容发生变化时重新读取正文。
struct TSClipSnapshot: Codable {
    var version: UUID?
    var paired = Set<String>()
    var items: [TSClipItem]?
    var error: String?
}

// 账户对应的设备选择和本机套接字地址。
enum TSClipState {
    static let changed = "com.iwmei.tunailscale.clipboard"

    static var endpoint: NWEndpoint? {
        TSShareState.container.map { .unix(path: $0.appendingPathComponent("clip.sock").path) }
    }

    // 从共享目录加载当前账户选择的节点。
    static func ids(_ scope: String) -> Set<String> {
        guard let file = TSShareState.container?.appendingPathComponent("clipboard-peers.json"),
              let data = try? Data(contentsOf: file),
              let all = try? JSONDecoder().decode([String: Set<String>].self, from: data) else { return [] }
        return all[scope] ?? []
    }

    // 只有主应用更新开关，成功落盘再通知运行中的收件进程。
    static func set(_ selected: Set<String>, scope: String) throws {
        guard let file = TSShareState.container?.appendingPathComponent("clipboard-peers.json") else {
            throw TSShareState.failure("共享容器不可用")
        }
        var all = [String: Set<String>]()
        if FileManager.default.fileExists(atPath: file.path) {
            all = try JSONDecoder().decode([String: Set<String>].self, from: Data(contentsOf: file))
        }
        all[scope] = selected.isEmpty ? nil : selected
        try JSONEncoder().encode(all).write(to: file, options: [.atomic, .completeFileProtection])
        notify_post(changed)
    }
}
