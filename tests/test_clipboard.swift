import Foundation
import Network

@main
struct TestClipboard {
    @MainActor
    final class SocketCheck {
        var port: NWEndpoint.Port?
        var received = [Data]()
        var server: TSClipPipe?
    }

    static func ck(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() { fatalError(label) }
        print("PASS: \(label)")
    }

    static func bytes(_ hex: String) -> Data {
        let chars = Array(hex)
        return Data(stride(from: 0, to: chars.count, by: 2).map { i in
            UInt8(String(chars[i...i + 1]), radix: 16)!
        })
    }

    @MainActor
    static func main() async throws {
        let a = "100.64.1.1", b = "100.64.2.2"
        let p = TSClipPeer(id: "peer-b", name: "B", ip: b)
        let q = TSClipPeer(id: "peer-c", name: "C", ip: "100.64.3.3")
        let body = "合成测试🧪\nsecond line\r\n\"quoted\"\\end"
        ck(TSClipWire.addr("100.64.0.0") && TSClipWire.addr("100.127.255.255") && !TSClipWire.addr("100.128.0.0") && !TSClipWire.addr("192.168.1.1"), "overlay address range")
        ck(TSClipWire.vld(String(repeating: "字", count: 21845)) && !TSClipWire.vld(String(repeating: "字", count: 21846)) && !TSClipWire.vld("a\0b") && !TSClipWire.vld(""), "UTF-8 byte and NUL boundaries")
        let framed = try TSClipWire.frm(TSClipPacket(a, b, n: 1, text: body))
        ck(framed.last == 10 && framed.dropLast().allSatisfy { $0 != 10 }, "JSON-LF framing")
        let decoded = try JSONDecoder().decode(TSClipPacket.self, from: framed.dropLast())
        ck(decoded.text == body && decoded.n == 1 && decoded.v == 1, "multilingual newline round trip")

        var gate = TSClipGate()
        ck(!gate.rcpt(decoded, from: a, to: b), "no data before two-party handshake")
        ck(!gate.rcpt(TSClipPacket(a, b, text: body), from: a, to: b), "no payload on heartbeat")
        ck(!gate.rcpt(TSClipPacket(b, a), from: a, to: b), "reject wrong source or destination")
        ck(gate.rcpt(TSClipPacket(a, b), from: a, to: b), "valid handshake")
        ck(gate.rcpt(decoded, from: a, to: b), "first payload")
        ck(!gate.rcpt(decoded, from: a, to: b), "reject replay")
        ck(gate.rcpt(TSClipPacket(a, b, n: 3, text: body), from: a, to: b), "increasing sequence")
        ck(!gate.rcpt(TSClipPacket(a, b, n: 2, text: body), from: a, to: b), "reject out-of-order")
        var next = TSClipGate()
        ck(!next.rcpt(TSClipPacket(a, b, n: 4, text: body), from: a, to: b), "fresh connection needs handshake")
        ck(TSClipWire.takesInbound(own: a, remote: b, outbound: true, transportReady: false), "Windows dial-only pending outbound")
        ck(!TSClipWire.takesInbound(own: a, remote: b, outbound: true, transportReady: true) && TSClipWire.takesInbound(own: b, remote: a, outbound: true, transportReady: true), "established simultaneous dial chooses smaller IP")
        ck(!TSClipWire.takesInbound(own: b, remote: a, outbound: false, transportReady: false), "reject duplicate inbound")

        var writes = TSClipWriteGate()
        ck(!writes.matches(body, count: 1, marked: true), "unknown clipboard cannot be deduplicated")
        writes.record(body, count: 1)
        ck(writes.matches(body, count: 1, marked: true), "identical remote text and unchanged marked clipboard deduplicates")
        ck(!writes.matches(body, count: 2, marked: true) && !writes.matches(body, count: 1, marked: false), "user edit or missing marker never deduplicates")
        ck(!writes.matches("different", count: 1, marked: true), "different remote text always proceeds")
        writes.clear()
        ck(!writes.matches(body, count: 1, marked: true), "session reset clears write deduplication")

        // 来自 Windows 生产 send() 实际经 TCP 发出的三个完整帧。
        let windowsFrames = [
            "7b22647374223a223130302e36342e302e32222c226e223a302c22737263223a223130302e36342e302e31222c2274657874223a6e756c6c2c2276223a317d0a",
            "7b22647374223a223130302e36342e302e32222c226e223a312c22737263223a223130302e36342e302e31222c2274657874223a2257696e646f7773e28692e6898be69cbaf09f9880222c2276223a317d0a",
            "7b22647374223a223130302e36342e302e32222c226e223a322c22737263223a223130302e36342e302e31222c2274657874223a22e8a18c315c6ee8a18c325c745c75303030315c5c5c22222c2276223a317d0a"
        ].map(bytes)
        let windowsPackets = try windowsFrames.map { try JSONDecoder().decode(TSClipPacket.self, from: $0.dropLast()) }
        let wa = "100.64.0.1", wb = "100.64.0.2"
        var wg = TSClipGate()
        ck(windowsFrames.allSatisfy { $0.last == 10 && $0.dropLast().allSatisfy { $0 != 10 } }, "Windows real TCP frames are LF delimited")
        ck(!wg.rcpt(windowsPackets[1], from: wa, to: wb), "Windows unpaired payload rejected")
        ck(!wg.rcpt(windowsPackets[0], from: wb, to: wa), "Windows incorrect endpoint rejected")
        ck(wg.rcpt(windowsPackets[0], from: wa, to: wb) && windowsPackets[0].text == nil, "Windows explicit null handshake accepted")
        ck(wg.rcpt(windowsPackets[1], from: wa, to: wb) && windowsPackets[1].text == "Windows→手机😀", "Windows Unicode payload accepted")
        ck(wg.rcpt(windowsPackets[2], from: wa, to: wb) && windowsPackets[2].text == "行1\n行2\t\u{0001}\\\"", "Windows multiline and escaped control payload accepted")
        ck(!wg.rcpt(windowsPackets[1], from: wa, to: wb), "Windows old sequence rejected")
        wg = TSClipGate()
        ck(!wg.rcpt(windowsPackets[2], from: wa, to: wb) && wg.rcpt(windowsPackets[0], from: wa, to: wb) && wg.rcpt(windowsPackets[1], from: wa, to: wb), "Windows reconnect resets sequence only after handshake")

        var queue = TSClipQueue()
        ck(queue.push(body, peer: nil, now: 10) { true }, "local copy records and protects")
        ck(!queue.push(body, peer: p, now: 10.4) { fatalError("racing write") } && queue.items.first?.held == true, "remote race retained without overwrite")
        ck(queue.push(body, peer: p, now: 11) { true }, "remote copy after guard applies")
        ck(queue.push(body, peer: p, now: 11.1) { true }, "same sender not throttled")
        ck(!queue.push(body, peer: q, now: 11.2) { fatalError("different sender write") }, "independent source race held")
        for i in 1...30 { _ = queue.push("test-\(i)", peer: nil, now: Double(i + 20)) { true } }
        ck(queue.items.count == 20 && queue.items.first?.text == "test-30", "history bounded in memory")
        queue.clr()
        ck(queue.items.isEmpty, "clear history")

        // 独立本机套接字，不接触真实剪贴板、Tailnet 或账号。
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let state = SocketCheck()
        listener.stateUpdateHandler = { update in
            MainActor.assumeIsolated { if case .ready = update { state.port = listener.port } }
        }
        listener.newConnectionHandler = { conn in
            MainActor.assumeIsolated {
                let socket = TSClipPipe(conn)
                state.server = socket
                socket.onLine = { state.received.append($0) }
                socket.start()
            }
        }
        listener.start(queue: .main)
        for _ in 0..<100 where state.port == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        guard let port = state.port else { fatalError("loopback listener unavailable") }
        let raw = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { raw.cancel(); state.server?.stop() }
        raw.start(queue: .main)
        let handshake = try TSClipWire.frm(TSClipPacket(a, b))
        let cut = handshake.count / 2
        raw.send(content: handshake.prefix(cut), completion: .contentProcessed { error in precondition(error == nil) })
        try await Task.sleep(nanoseconds: 40_000_000)
        ck(state.received.isEmpty, "partial frame not delivered")
        raw.send(content: handshake.suffix(from: cut) + framed, completion: .contentProcessed { error in precondition(error == nil) })
        for _ in 0..<100 where state.received.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        ck(state.received == [handshake.dropLast(), framed.dropLast()], "TCP fragmented and coalesced frames")
        raw.send(content: windowsFrames.reduce(into: Data()) { $0.append($1) }, completion: .contentProcessed { error in precondition(error == nil) })
        for _ in 0..<100 where state.received.count < 5 { try await Task.sleep(nanoseconds: 20_000_000) }
        ck(Array(state.received.suffix(3)) == windowsFrames.map { $0.dropLast() }, "Windows production wire fixtures through Swift TCP parser")
    }
}
