// 读取当前隧道已传完的文件，固定一次收件决定的范围。
import Foundation

// 对应官方 apitype.WaitingFile 的原始字段。
struct TSDropFile: Codable, Hashable {
    let name: String
    let size: Int64
    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case size = "Size"
    }
}

// 文件页与全局窗口共享同一份不可变清单和互斥锁。
struct TSDropBatch {
    let source: TSShareState
    let files: [TSDropFile]
    private let lease: TSAccountLease?
    static let history = URL(fileURLWithPath: "/var/mobile/Downloads", isDirectory: true)
    #if os(iOS)
    // 由“文件”App 解析“我的 iPhone”，不固化容器路径。
    static var downloads: URL? {
        TSLocalAPI.dwnlds()
    }
    #endif
    static let changed = "com.iwmei.tunailscale.inbox.changed"
    static let windowLock = "drop-hud.lock"

    // 收件箱和本地恢复清单使用相同的文件名和长度校验。
    static func lst(_ data: Data) throws -> [TSDropFile] {
        let list = try JSONDecoder().decode([TSDropFile]?.self, from: data) ?? []
        var names = Set<String>()
        for file in list {
            guard file.size >= 0, !file.name.isEmpty, file.name != ".", file.name != "..",
                  !file.name.contains("/"), !file.name.contains("\0"), names.insert(file.name).inserted else {
                throw TSShareState.failure("收件清单无效")
            }
        }
        return list
    }

    // 恢复、清理和接收互斥，CLI 继承领取中的锁。
    static func lck() throws -> TSAccountLease? {
        #if os(iOS)
        guard let group = TSShareState.container else { throw TSShareState.failure("共享容器不可用") }
        return try TSAccountLease(file: group.appendingPathComponent("inbox.lock"), exclusive: true, inherit: true)
        #else
        return nil
        #endif
    }

    // 重试只展示原清单中仍在收件箱且大小一致的文件。
    init?(_ data: Data, from source: TSShareState, matching: [TSDropFile]? = nil) throws {
        let list = try Self.lst(data)
        let wanted = matching.map(Set.init)
        let selected = list.filter { wanted?.contains($0) ?? true }
        guard !selected.isEmpty else { return nil }
        files = selected
        self.source = source
        lease = try Self.lck()
    }

    // 校验账户、节点和隧道，拒绝切换前发出的迟到请求。
    func mtchs(_ state: TSShareState) -> Bool {
        let a = source.account, b = state.account
        return source.socket == state.socket && a.id == b.id && a.serverUrl == b.serverUrl
            && a.name == b.name && a.nodeID == b.nodeID && b.isActive && !b.isExpired
    }

    // 核对本次操作所在的隧道，断开后不再领取或删除。
    static func cnnctd(_ socket: String) async throws -> Bool {
        let status = try await TSLocalAPI.fetchStatus(socketPath: socket)
        return status.backendState == "Running" && !status.keyExpired
    }

    // 仅在有待收文件时核对后台当前账户，不在长轮询中持有账户锁。
    static func rqst(_ state: TSShareState, wait: Bool, matching: [TSDropFile]? = nil) async throws -> Self? {
        guard state.socket == TSLocalAPI.defaultSocketPath(), state.account.isActive,
              !state.account.profileId.isEmpty, !state.account.isExpired else { return nil }
        var data: Data? = try await rdinbx(state.socket, wait)
        // 合并相邻到达的传输，展示后锁定清单，迟到的文件留待下轮确认。
        if wait, let initial = data, let list = try JSONDecoder().decode([TSDropFile]?.self, from: initial), !list.isEmpty {
            try await Task.sleep(nanoseconds: 900_000_000)
            data = try await rdinbx(state.socket, false)
        }
        guard let data = data, let batch = try Self(data, from: state, matching: matching) else { return nil }
        guard try await cnnctd(state.socket) else { return nil }
        let profiles = try await TSLocalAPI.listProfiles(socketPath: state.socket)
        guard profiles.contains(where: state.matches), batch.mtchs(try TSShareState.load()) else {
            throw TSShareState.failure("后台账户已改变")
        }
        return batch
    }

    // 使用同一隧道查询当前已完成的文件。
    private static func rdinbx(_ socket: String, _ wait: Bool) async throws -> Data? {
        try await withCheckedThrowingContinuation { result in
            TSLocalAPI.inbox(socketPath: socket, wait: wait) { data, error in
                if let error = error { result.resume(throwing: error) }
                else { result.resume(returning: data) }
            }
        }
    }
}
