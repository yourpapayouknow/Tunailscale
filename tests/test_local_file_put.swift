import Foundation
import Network

@main
struct TestLocalFilePut {
    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        precondition(condition(), name); print("PASS: \(name)")
    }

    @MainActor final class Server {
        var ready = false, received = false, watcher: NWConnection?
        var connections: [NWConnection] = []
        var progress: [Int64] = [], result: TSFilePutResult?
        let payload: Data, name: String, peer: String
        init(_ payload: Data, name: String, peer: String) { self.payload = payload; self.name = name; self.peer = peer }
        func accept(_ conn: NWConnection) {
            connections.append(conn); conn.start(queue: .main); read(conn, data: Data())
        }
        func read(_ conn: NWConnection, data: Data) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, eof, error in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    var all = data; if let bytes { all.append(bytes) }
                    let separator = Data("\r\n\r\n".utf8)
                    guard let head = all.range(of: separator) else { if !eof && error == nil { self.read(conn, data: all) }; return }
                    let header = String(decoding: all[..<head.lowerBound], as: UTF8.self)
                    if header.hasPrefix("GET /localapi/v0/watch-ipn-bus?mask=64 ") {
                        self.watcher = conn
                        conn.send(content: Data("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{}\n".utf8), completion: .contentProcessed { _ in })
                        return
                    }
                    precondition(header.hasPrefix("PUT \(TSLocalFilePut.path(peer: self.peer, name: self.name)!) HTTP/1.0\r\n"))
                    precondition(header.contains("Content-Length: \(self.payload.count)\r\n"))
                    let body = Data(all[head.upperBound...])
                    if body.count < self.payload.count { if !eof && error == nil { self.read(conn, data: all) }; return }
                    precondition(body == self.payload); self.received = true
                    Task { @MainActor in
                        for _ in 0..<100 where self.watcher == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
                        let started = ISO8601DateFormatter().string(from: Date().addingTimeInterval(1))
                        let msg: [String: Any] = ["OutgoingFiles": [["ID":"real-send", "PeerID":self.peer, "Name":self.name, "Started":started, "DeclaredSize":self.payload.count, "Sent":self.payload.count / 2, "Finished":false]]]
                        var line = try! JSONSerialization.data(withJSONObject: msg); line.append(10)
                        self.watcher?.send(content: line, completion: .contentProcessed { _ in })
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        // 写完完整 Content-Length 保持 socket 打开，客户端必须立即完成。
                        conn.send(content: Data("HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\n{}".utf8), completion: .contentProcessed { _ in })
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        conn.send(content: Data("\n".utf8), completion: .contentProcessed { _ in })
                    }
                }
            }
        }
    }

    @MainActor static func main() async throws {
        var parser = TSFilePutHTTP()
        let first = try parser.feed(Data("HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\n{}".utf8), eof: false)
        check(first == nil, "partial response is not success")
        let second = try parser.feed(Data("\n".utf8), eof: false)
        check(second?.0 == 200 && second?.1 == Data("{}\n".utf8), "complete HTTP Content-Length finishes without EOF")
        var broken = TSFilePutHTTP()
        do { _ = try broken.feed(Data("HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\n{}".utf8), eof: true); preconditionFailure("truncated response") } catch { print("PASS: reject truncated response") }
        var noLength = TSFilePutHTTP()
        let untilEOF = try noLength.feed(Data("HTTP/1.0 200 OK\r\n\r\n{}".utf8), eof: false)
        let atEOF = try noLength.feed(Data(), eof: true)
        check(untilEOF == nil && atEOF?.0 == 200, "HTTP/1.0 EOF framing")
        check(TSLocalFilePut.path(peer: "node-ID", name: "中文 #.txt") == "/localapi/v0/file-put/node-ID/%E4%B8%AD%E6%96%87%20%23.txt", "stable node and escaped file path")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("put-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("multi.zip")
        let payload = Data(repeating: 0x5A, count: 180000)
        try payload.write(to: file)
        let socket = root.appendingPathComponent("api.sock").path
        let server = Server(payload, name: file.lastPathComponent, peer: "node-test")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socket)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel(); server.connections.forEach { $0.cancel() } }
        listener.stateUpdateHandler = { state in MainActor.assumeIsolated { if case .ready = state { server.ready = true } } }
        listener.newConnectionHandler = { conn in MainActor.assumeIsolated { server.accept(conn) } }
        listener.start(queue: .main)
        for _ in 0..<100 where !server.ready { try await Task.sleep(nanoseconds: 10_000_000) }
        check(server.ready, "real isolated Unix LocalAPI listener")
        let task = TSLocalFilePut(socket: socket, peer: server.peer, file: file, bytes: Int64(payload.count), progress: { value in
            Task { @MainActor in server.progress.append(value) }
        }, completion: { result in Task { @MainActor in server.result = result } })
        task.start()
        for _ in 0..<400 where server.result == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        check(server.received, "disk read streams exact multi-chunk payload to Unix socket")
        if case .response(let code, let body)? = server.result { check(code == 200 && body == Data("{}\n".utf8), "actual fragmented daemon receipt succeeds without EOF") }
        else { preconditionFailure("no real LocalAPI response") }
        check(server.progress == [Int64(payload.count / 2)], "real OutgoingFiles event is sole progress source")
    }
}
