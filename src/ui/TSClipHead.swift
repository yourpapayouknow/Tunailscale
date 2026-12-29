// 主应用、后台收件进程与协议测试共用的系统接口。
@_exported import Foundation
@_exported import Network
#if os(iOS)
@_exported import SwiftUI
@_exported import UIKit
#endif

// 逐台记录管理员已选的节点，以当前隧道返回的地址建立连接。
struct TSClipPeer: Equatable {
    let id: String
    let name: String
    let ip: String
}

// 限定到Tailnet的原生IPv4地址，禁止把任意主机名或其他网络用作目标。
enum TSClipWire {
    static let port: NWEndpoint.Port = 47831
    static let limit = 65536
    static let frame = limit * 6 + 512

    // 检查100.64.0.0/10的地址范围。
    static func addr(_ ip: String) -> Bool {
        guard let raw = IPv4Address(ip)?.rawValue else { return false }
        return raw[0] == 100 && raw[1] & 192 == 64
    }

    // 只传输非空、可由Windows原样表示的UTF-8文本。
    static func vld(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= limit && !text.utf8.contains(0)
    }

    // 尚未建立的主动连接不能阻挡授权对端主动发起会话。
    static func takesInbound(own: String, remote: String, outbound: Bool, transportReady: Bool) -> Bool {
        outbound && (!transportReady || own > remote)
    }

    // 限制单个消息的大小，换行符只出现在完整JSON帧末尾。
    static func frm<T: Encodable>(_ value: T) throws -> Data {
        var bytes = try JSONEncoder().encode(value)
        bytes.append(10)
        return bytes
    }
}

// 零序号是无正文的握手与心跳，正序号仅在当前有序TCP连接内有效。
struct TSClipPacket: Codable {
    let v: Int
    let src: String
    let dst: String
    let n: UInt64
    let text: String?

    // 使用实际的连接地址标记本次发送。
    init(_ src: String, _ dst: String, n: UInt64 = 0, text: String? = nil) {
        v = 1
        self.src = src
        self.dst = dst
        self.n = n
        self.text = text
    }
}

// 每次重连独立握手，旧连接的消息不能进入新连接。
struct TSClipGate {
    private(set) var ready = false
    private var last: UInt64 = 0

    // 拒绝未经互选确认的正文、错误地址和倒序重放。
    mutating func rcpt(_ packet: TSClipPacket, from: String, to: String) -> Bool {
        guard packet.v == 1, packet.src == from, packet.dst == to else { return false }
        if packet.n == 0 {
            guard packet.text == nil else { return false }
            ready = true
            return true
        }
        guard ready, packet.n > last, let text = packet.text, TSClipWire.vld(text) else { return false }
        last = packet.n
        return true
    }
}

// 只去重本进程已成功写入、且仍留在同一系统变更代次上的远端文本。
struct TSClipWriteGate {
    private var text: String?
    private var count: Int?

    func matches(_ body: String, count: Int, marked: Bool) -> Bool {
        marked && self.count == count && text == body
    }

    mutating func record(_ body: String, count: Int) {
        text = body
        self.count = count
    }

    mutating func clear() {
        text = nil
        count = nil
    }
}

// 活动会话最近20条，只通过本机进程间通道读取。
struct TSClipItem: Codable, Identifiable, Equatable {
    let id: UUID
    let at: Date
    let name: String
    let text: String
    let held: Bool
}

// 将本机复制和远端到达放在同一条串行时间线上。
struct TSClipQueue {
    private(set) var items: [TSClipItem] = []
    private var lastSource: String?
    private var lastTime = -Double.infinity

    // 本机修改后保留短暂保护期，恢复记录也不重新广播。
    mutating func protect(_ now: Double) {
        lastSource = ""
        lastTime = now
    }

    // 相邻的不同来源只入队，当前来源连续复制时仍然跟随最新内容。
    @discardableResult
    mutating func push(_ body: String, peer: TSClipPeer?, now: Double, apply: () -> Bool) -> Bool {
        guard TSClipWire.vld(body) else { return false }
        let source = peer?.id ?? ""
        let racing = peer != nil && source != lastSource && now - lastTime < 0.8
        let held = racing || !apply()
        if !held {
            lastTime = now
            lastSource = source
        }
        items.insert(TSClipItem(id: UUID(), at: Date(), name: peer?.name ?? "", text: body, held: held), at: 0)
        if items.count > 20 { items.removeLast() }
        return !held
    }

    // 清空可见内容，保留当前写入保护时间。
    mutating func clr() { items.removeAll() }
}

// 读写有上限的JSON行，网络和共享容器中的本机套接字共用。
final class TSClipPipe {
    let connection: NWConnection
    private var partial = Data()
    private var done = false
    private var pending = 0
    private let limit: Int
    var onLine: ((Data) -> Void)?
    var onEnd: (() -> Void)?

    // 按通信方向设置最大接收长度。
    init(_ connection: NWConnection, limit: Int = TSClipWire.frame) {
        self.connection = connection
        self.limit = limit
    }

    // 所有连接状态与剪贴板操作在主队列串行交付。
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled, .waiting: self?.stop()
            default: break
            }
        }
        connection.start(queue: .main)
        rd()
    }

    // 丢弃积压的慢连接，不在恢复后发送一批过期文字。
    func snd<T: Encodable>(_ obj: T, end: Bool = false) {
        guard !done, pending < 4, let data = try? TSClipWire.frm(obj) else { stop(); return }
        pending += 1
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pending -= 1
            if error != nil || end { self.stop() }
        })
    }

    // 逐段处理拆包和粘包，异常连接限长断开。
    private func rd() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, eof, error in
            guard let self, !self.done else { return }
            if let bytes {
                for part in bytes.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
                    if part.offset > 0 {
                        let line = self.partial
                        self.partial = Data()
                        self.onLine?(line)
                        if self.done { return }
                    }
                    guard self.partial.count + part.element.count <= self.limit else { self.stop(); return }
                    self.partial.append(part.element)
                }
            }
            if eof || error != nil { self.stop() } else { self.rd() }
        }
    }

    // 使迟到的读写回调失效。
    func stop() {
        guard !done else { return }
        done = true
        connection.cancel()
        onLine = nil
        onEnd?()
        onEnd = nil
    }
}
