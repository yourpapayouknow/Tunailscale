// 通过原生 Unix LocalAPI 将文件交给 tailscaled 的官方 Taildrop 发送器。
import Foundation
import Network

enum TSFilePutResult {
    case response(Int, Data)
    case failed(String)
    case unconfirmed
    case cancelled
}

protocol TSFilePutOperation: AnyObject {
    func start()
    func cancel()
}

typealias TSFilePutFactory = (String, String, URL, Int64, @escaping (Int64) -> Void, @escaping (TSFilePutResult) -> Void) -> TSFilePutOperation

// HTTP/1.0 Unix 请求：仅接收完整且有界的响应，已知长度时不等 TCP EOF。
struct TSFilePutHTTP {
    private var buffer = Data()
    private var status: Int?
    private var length: Int?
    private static let separator = Data("\r\n\r\n".utf8)

    mutating func feed(_ data: Data, eof: Bool) throws -> (Int, Data)? {
        buffer.append(data)
        if status == nil {
            guard let split = buffer.range(of: Self.separator) else {
                if eof || buffer.count > 16384 { throw URLError(.badServerResponse) }
                return nil
            }
            guard split.lowerBound <= 16384,
                  let header = String(data: buffer[..<split.lowerBound], encoding: .ascii) else { throw URLError(.badServerResponse) }
            let lines = header.components(separatedBy: "\r\n")
            let parts = lines[0].split(separator: " ")
            guard parts.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(String(parts[0])),
                  let code = Int(parts[1]), (200...599).contains(code) else { throw URLError(.badServerResponse) }
            status = code
            for line in lines.dropFirst() {
                let pair = line.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = pair[0].lowercased(), value = pair[1].trimmingCharacters(in: .whitespaces)
                if key == "content-length" {
                    guard let count = Int(value), (0...65536).contains(count), length == nil || length == count else { throw URLError(.badServerResponse) }
                    length = count
                } else if key == "transfer-encoding" { throw URLError(.badServerResponse) }
            }
            buffer = Data(buffer[split.upperBound...])
        }
        guard buffer.count <= 65536, let status else { throw URLError(.badServerResponse) }
        if let length {
            guard buffer.count <= length else { throw URLError(.badServerResponse) }
            if buffer.count == length { return (status, buffer) }
            if eof { throw URLError(.badServerResponse) }
        } else if eof { return (status, buffer) }
        return nil
    }
}

// 只认本次同节点、同文件、同大小、尚未结束的官方 OutgoingFile 更新。
struct TSFilePutProgressFilter {
    let peer: String
    let name: String
    let bytes: Int64
    let since: Date
    private var id: String?
    private(set) var sent: Int64 = 0

    init(peer: String, name: String, bytes: Int64, since: Date) {
        self.peer = peer; self.name = name; self.bytes = bytes; self.since = since
    }

    mutating func update(_ data: Data) -> Int64? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["OutgoingFiles"] as? [[String: Any]] else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for entry in entries {
            guard entry["PeerID"] as? String == peer, let filename = entry["Name"] as? String,
                  filename.removingPercentEncoding == name, entry["DeclaredSize"] as? Int64 == bytes,
                  entry["Finished"] as? Bool != true, let key = entry["ID"] as? String, !key.isEmpty,
                  let started = entry["Started"] as? String else { continue }
            let date = format.date(from: started) ?? ISO8601DateFormatter().date(from: started)
            guard let date, date >= since.addingTimeInterval(-0.01), id == nil || id == key,
                  let count = entry["Sent"] as? Int64, count >= sent, count >= 0 else { continue }
            id = key
            let next = min(bytes, count)
            if next > sent { sent = next; return sent }
        }
        return nil
    }
}

final class TSLocalFilePut: TSFilePutOperation {
    private let socket: String, peer: String
    private let file: URL, bytes: Int64
    private let progress: (Int64) -> Void, completion: (TSFilePutResult) -> Void
    private let queue = DispatchQueue(label: "com.iwmei.tunailscale.file-put")
    private var upload: NWConnection?, watcher: NWConnection?, input: FileHandle?
    private var timeout: DispatchSourceTimer?, finished = false, attempted = false
    private var activity = ProcessInfo.processInfo.systemUptime, written: Int64 = 0
    private var response = TSFilePutHTTP(), watchBuffer = Data(), watchHeader = false
    private var watchFilter: TSFilePutProgressFilter?
    private static let separator = Data("\r\n\r\n".utf8)
    private static let pathChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    init(socket: String, peer: String, file: URL, bytes: Int64, progress: @escaping (Int64) -> Void, completion: @escaping (TSFilePutResult) -> Void) {
        self.socket = socket; self.peer = peer; self.file = file; self.bytes = bytes
        self.progress = progress; self.completion = completion
    }

    static func path(peer: String, name: String) -> String? {
        guard !peer.isEmpty, !name.isEmpty, !name.utf8.contains(0), !name.contains("/"),
              let id = peer.addingPercentEncoding(withAllowedCharacters: pathChars),
              let filename = name.addingPercentEncoding(withAllowedCharacters: pathChars) else { return nil }
        return "/localapi/v0/file-put/\(id)/\(filename)"
    }

    func start() { queue.async { [self] in begin() } }
    func cancel() { queue.async { [self] in finish(.cancelled) } }

    private func begin() {
        guard !finished, bytes >= 0, let path = Self.path(peer: peer, name: file.lastPathComponent),
              let handle = try? FileHandle(forReadingFrom: file) else { finish(.failed("无法读取待发送文件")); return }
        input = handle
        activity = ProcessInfo.processInfo.systemUptime
        watchFilter = TSFilePutProgressFilter(peer: peer, name: file.lastPathComponent, bytes: bytes, since: Date())
        watch()
        let conn = NWConnection(to: .unix(path: socket), using: .tcp)
        upload = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.upload === conn, !self.finished else { return }
            switch state {
            case .ready:
                let header = "PUT \(path) HTTP/1.0\r\nHost: local-tailscaled.sock\r\nContent-Type: application/octet-stream\r\nContent-Length: \(self.bytes)\r\nConnection: close\r\n\r\n"
                self.attempted = true
                self.receive()
                self.send(Data(header.utf8))
            case .failed, .cancelled: self.failTransport()
            default: break
            }
        }
        conn.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, ProcessInfo.processInfo.systemUptime - self.activity >= 60 else { return }
            self.failTransport()
        }
        timeout = timer; timer.resume()
    }

    private func send(_ data: Data) {
        guard let upload, !finished else { return }
        upload.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.finished else { return }
            guard error == nil else { self.failTransport(); return }
            self.activity = ProcessInfo.processInfo.systemUptime
            self.pump()
        })
    }

    private func pump() {
        guard let input, written < bytes, !finished else { return }
        do {
            guard let data = try input.read(upToCount: Int(min(65536, bytes - written))), !data.isEmpty else { failTransport(); return }
            written += Int64(data.count)
            send(data)
        } catch { failTransport() }
    }

    private func receive() {
        guard let upload, !finished else { return }
        upload.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, eof, error in
            guard let self, !self.finished else { return }
            do {
                if let data, !data.isEmpty { self.activity = ProcessInfo.processInfo.systemUptime }
                if let reply = try self.response.feed(data ?? Data(), eof: eof && error == nil) {
                    self.finish(.response(reply.0, reply.1))
                } else if eof || error != nil { self.failTransport() }
                else { self.receive() }
            } catch { self.failTransport() }
        }
    }

    // HTTP/1.0 长连接订阅官方 JSON 行；失败仅失去进度，不影响发送与最终回执。
    private func watch() {
        let conn = NWConnection(to: .unix(path: socket), using: .tcp)
        watcher = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.watcher === conn, !self.finished else { return }
            if case .ready = state {
                let request = "GET /localapi/v0/watch-ipn-bus?mask=64 HTTP/1.0\r\nHost: local-tailscaled.sock\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(request.utf8), completion: .contentProcessed { [weak self] error in
                    if error == nil { self?.readWatch() } else { self?.endWatch() }
                })
            }
        }
        conn.start(queue: queue)
    }

    private func readWatch() {
        guard let watcher, !finished else { return }
        watcher.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, eof, error in
            guard let self, !self.finished else { return }
            if let data { self.watchBuffer.append(data) }
            if !self.watchHeader {
                if let end = self.watchBuffer.range(of: Self.separator) {
                    let header = String(decoding: self.watchBuffer[..<end.lowerBound], as: UTF8.self)
                    let parts = header.components(separatedBy: "\r\n")[0].split(separator: " ")
                    guard parts.count >= 2, parts[1] == "200", !header.lowercased().contains("transfer-encoding:") else { self.endWatch(); return }
                    self.watchHeader = true; self.watchBuffer = Data(self.watchBuffer[end.upperBound...])
                } else if self.watchBuffer.count > 16384 { self.endWatch(); return }
            }
            if self.watchHeader {
                while let newline = self.watchBuffer.firstIndex(of: 10) {
                    let line = Data(self.watchBuffer[..<newline]); self.watchBuffer = Data(self.watchBuffer[(newline + 1)...])
                    if let sent = self.watchFilter?.update(line) {
                        self.activity = ProcessInfo.processInfo.systemUptime; self.progress(sent)
                    }
                }
            }
            if eof || error != nil || self.watchBuffer.count > 1048576 { self.endWatch() }
            else { self.readWatch() }
        }
    }

    private func endWatch() { watcher?.cancel(); watcher = nil; watchBuffer.removeAll() }
    private func failTransport() { finish(attempted ? .unconfirmed : .failed("无法连接后台文件服务")) }
    private func finish(_ result: TSFilePutResult) {
        guard !finished else { return }; finished = true
        timeout?.cancel(); timeout = nil; upload?.cancel(); upload = nil; endWatch()
        try? input?.close(); input = nil
        completion(result)
    }
}
